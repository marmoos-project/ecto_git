defmodule GitStore.Consensus.RepoServer do
  @moduledoc false
  # One repository's side of the consensus, started on demand by
  # GitStore.Consensus and stopped when idle: its token (from the record in
  # .git/config), the claim this writer has in flight, the claim it is
  # asking its user about, and the handover it is making. See the
  # moduledoc of GitStore.Consensus and docs/consensus.md §5.1, §6.
  #
  # Never two holders: the giver drops its token (record: token nil, given)
  # before it sends the grant, and the claimant holds only once it has it.
  use GenServer, restart: :temporary

  require Logger

  alias GitStore.Adapter
  alias GitStore.Consensus
  alias GitStore.Consensus.Guard
  alias GitStore.Consensus.History
  alias GitStore.Consensus.Integration
  alias GitStore.Consensus.Message
  alias GitStore.Consensus.Record
  alias GitStore.Consensus.Token
  alias GitStore.GitRepo
  alias GitStore.Utils

  def start_link({service, prefix}) do
    GenServer.start_link(__MODULE__, {service, prefix},
      name: Consensus.server_name(service, prefix)
    )
  end

  @impl GenServer
  def init({service, prefix}) do
    config = Consensus.config(service)

    with true <- Adapter.prefix?(prefix),
         path = Adapter.repository(Utils.adapter_meta(config.repo), prefix).path,
         true <- File.exists?(Path.join(path, ".git")),
         {:ok, git_repo} <- GitRepo.read(path),
         {:ok, record} <- Record.read(git_repo) do
      :ok = Consensus.register_inbox(service, prefix)

      state = %{
        service: service,
        prefix: prefix,
        config: config,
        git_repo: git_repo,
        record: record,
        # The claim of this writer: waiters, where it went, its stage.
        claim: nil,
        # {reason, monotonic ms}: a refusal answered again for claim_ttl.
        refusal: nil,
        # A claim the release policy asks the user about.
        asking: nil,
        # The handover in progress, from the fence to the grant or cancel.
        handing: nil,
        # The holder's: by writer, the commit integration stopped at.
        conflicts: %{},
        # By writer, the ref its writer branch was last received at.
        sources: %{},
        # The commit of main last announced.
        announced: nil,
        # By writer, a commit of main it has (the base it announced its
        # branch from): the base of the packs of main sent to it.
        known: %{}
      }

      state = %{state | announced: have(state)}

      {:ok, resume(state), config.idle_timeout}
    else
      false -> {:stop, {:not_found, prefix}}
      {:error, reason} -> {:stop, reason}
    end
  end

  # After a restart, from the record (docs/consensus.md §10).
  defp resume(state) do
    history = holder(state)

    state =
      case {state.record, history} do
        # Stopped between the fence and the accept: the offer is lost, the
        # token kept.
        {%Record{token: %Token{epoch: n}}, %Token{holder: other, epoch: e}}
        when other != state.config.writer and e == n + 1 ->
          keep(state, e + 1)

        {%Record{accepted: {giver, epoch}}, _history} ->
          state
          |> Map.put(:claim, accepted_claim(giver, epoch, fence_of(state, giver, epoch)))
          |> schedule_query()

        _other ->
          state
      end

    # The checkout follows the token, for a repository under a consensus.
    cond do
      holds?(state) -> lock(state, fn -> to_main(state) end)
      history != nil or state.record != %Record{} -> lock(state, fn -> to_writer(state) end)
      true -> :ok
    end

    state
  end

  ###
  ### Calls
  ###

  @impl GenServer
  def handle_call({:intent, sensibility}, from, state) do
    cond do
      holds?(state) ->
        reply({:ok, :main}, state)

      # Nobody holds it: written as before.
      not under_consensus?(state) ->
        reply({:ok, :main}, state)

      sensibility == :free ->
        reply({:ok, {:branch, branch(state)}}, state)

      # Handing it over: writes go to the writer branch meanwhile.
      state.handing != nil ->
        reply(answer_for(state, sensibility, :pending), state)

      reason = fresh_refusal(state) ->
        reply(answer_for(state, sensibility, reason), state)

      true ->
        timer = Process.send_after(self(), {:claim_wait, from}, state.config.claim_wait)
        waiter = {from, sensibility, timer}

        case state.claim do
          nil -> noreply(start_claim(state, waiter))
          claim -> noreply(%{state | claim: %{claim | waiters: [waiter | claim.waiters]}})
        end
    end
  end

  # Before a write (Consensus.write/4): the checkout where it goes, and
  # the worktree's path when it is one.
  def handle_call({:checkout, :main}, _from, state) do
    cond do
      holds?(state) -> reply(ok_nil(lock(state, fn -> to_main(state) end)), state)
      not under_consensus?(state) -> reply({:ok, nil}, state)
      true -> reply({:error, :not_holder}, state)
    end
  end

  def handle_call({:checkout, {:branch, _name}}, _from, state) do
    case lock(state, fn -> to_writer(state) end) do
      :ok -> reply({:ok, worktree(state)}, state)
      error -> reply(error, state)
    end
  end

  def handle_call(:take_over, _from, state) do
    case takeover(state) do
      {:ok, token, state} -> reply({:ok, token}, state)
      {:error, reason} -> reply({:error, reason}, state)
    end
  end

  def handle_call(:announce, _from, state) do
    cond do
      holds?(state) -> reply(:ok, announce_main(state, true))
      under_consensus?(state) -> reply(:ok, announce_branch(state))
      true -> reply(:ok, state)
    end
  end

  def handle_call({:integrate, writer}, _from, state) do
    if holds?(state) do
      {result, state} = integrate(state, writer)
      reply(result, state)
    else
      reply({:error, :not_holder}, state)
    end
  end

  def handle_call({:resolve, writer, commit, how}, _from, state) do
    case {holds?(state), state.conflicts} do
      {true, %{^writer => {^commit, _paths}}} ->
        {result, state} = resolve(state, writer, commit, how)
        reply(result, state)

      {false, _conflicts} ->
        reply({:error, :not_holder}, state)

      _other ->
        reply({:error, :not_found}, state)
    end
  end

  def handle_call({:answer, ref, answer}, _from, %{asking: %{ref: ref} = asking} = state) do
    Consensus.unregister_answer(state.service, ref)
    Process.cancel_timer(asking.timer)
    state = %{state | asking: nil}

    case answer do
      :accept ->
        reply(:ok, handover(state, asking.claimant, asking.have))

      :refuse ->
        reply(:ok, tap(state, &send_to(&1, asking.claimant, %Message.Refused{repo: &1.prefix})))
    end
  end

  def handle_call({:answer, _ref, _answer}, _from, state), do: reply({:error, :not_found}, state)

  def handle_call(:adopt, _from, state) do
    author = author(state)

    result =
      lock(state, fn ->
        with :ok <- to_main(state), do: History.adopt(state.git_repo, writer(state), author)
      end)

    case result do
      {:ok, token} ->
        Consensus.publish(state.service, state.prefix, {:holder, token.holder, token.epoch})
        reply({:ok, token}, state |> reload() |> announce_main())

      error ->
        reply(error, state)
    end
  end

  def handle_call(:status, _from, state) do
    status = %{
      holds: holds?(state),
      token: state.record.token,
      holder: holder(state),
      claim: claim_status(state.claim),
      claimed_by: claimed_by(state),
      given: state.record.given,
      branch: branch(state),
      ahead: ahead(state),
      conflicts: state.conflicts
    }

    reply({:ok, status}, state)
  end

  defp claim_status(nil), do: nil
  defp claim_status(%{stage: :accepted, epoch: epoch}), do: {:accepted, epoch}
  defp claim_status(_claim), do: :pending

  defp claimed_by(%{handing: %{to: to}}), do: to
  defp claimed_by(%{asking: %{claimant: claimant}}), do: claimant
  defp claimed_by(_state), do: nil

  ###
  ### The claimant's side
  ###

  defp start_claim(state, waiter) do
    claim = %{
      id: make_ref(),
      waiters: [waiter],
      to: nil,
      followed: false,
      stage: :sent,
      epoch: nil,
      giver: nil,
      fence: nil
    }

    state = %{state | claim: claim}
    message = %Message.Claim{repo: state.prefix, have: have(state)}

    case claim_target(state) do
      nil ->
        if Consensus.reachable(state.service) == [] do
          end_claim(state, :unreachable)
        else
          Consensus.broadcast(state.service, state.prefix, message)
          # Nobody answering a broadcast in time: nobody reachable holds it.
          Process.send_after(self(), {:claim_quiet, claim.id}, state.config.claim_wait)
          put_claim(state, to: :broadcast) |> expire_claim()
        end

      to ->
        case Consensus.send(state.service, to, message) do
          :ok -> state |> put_claim(to: to) |> expire_claim()
          {:error, :not_connected} -> end_claim(state, :unreachable)
        end
    end
  end

  # The holder `main` names, or the writer this one gave the token to.
  defp claim_target(state) do
    case {state.record.given, holder(state)} do
      {{to, _epoch}, _history} -> to
      {nil, %Token{holder: holder}} -> if holder != writer(state), do: holder
      {nil, nil} -> nil
    end
  end

  # A claim the holder never answers ends, unless an offer was accepted.
  defp expire_claim(state) do
    config = state.config
    after_ms = config.answer_timeout + config.offer_timeout + config.claim_wait
    Process.send_after(self(), {:claim_expire, state.claim.id}, after_ms)
    state
  end

  defp put_claim(state, changes), do: %{state | claim: Map.merge(state.claim, Map.new(changes))}

  defp accepted_claim(giver, epoch, fence) do
    %{
      id: make_ref(),
      waiters: [],
      to: giver,
      followed: true,
      stage: :accepted,
      epoch: epoch,
      giver: giver,
      fence: fence
    }
  end

  # The claim ends without the token: every waiter answered, the refusal
  # cached.
  defp end_claim(%{claim: claim} = state, reason) do
    state =
      if claim.stage == :accepted,
        do: write_record(state, %{state.record | accepted: nil}),
        else: state

    state = if reason == :unreachable, do: unreachable(state), else: state

    # Answered once the record says what the answer says.
    for {from, sensibility, timer} <- claim.waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, answer_for(state, sensibility, reason))
    end

    Consensus.publish(state.service, state.prefix, {:claim, reason})

    refusal =
      if reason in [:refused, :unreachable], do: {reason, now()}, else: state.refusal

    %{state | claim: nil, refusal: refusal}
  end

  defp answer_for(_state, _sensibility, :ok), do: {:ok, :main}
  defp answer_for(state, :branch, reason), do: {:ok, {:branch, branch(state)}, reason}
  defp answer_for(_state, :forbid, reason), do: {:error, reason}

  defp fresh_refusal(%{refusal: {reason, at}, config: config}) do
    if now() - at < config.claim_ttl, do: reason
  end

  defp fresh_refusal(_state), do: nil

  defp receive_not_holder(%{claim: %{stage: :sent} = claim} = state, from, hint) do
    cond do
      hint not in [nil, writer(state), from] and not claim.followed ->
        message = %Message.Claim{repo: state.prefix, have: have(state)}

        case Consensus.send(state.service, hint, message) do
          :ok -> put_claim(state, to: hint, followed: true)
          {:error, :not_connected} -> end_claim(state, :unreachable)
        end

      claim.to == from ->
        end_claim(state, :unreachable)

      true ->
        state
    end
  end

  defp receive_not_holder(state, _from, _hint), do: state

  defp receive_offer(%{claim: %{stage: :sent}} = state, from, %Message.Offer{} = offer) do
    case sync(state, from, offer) do
      :ok ->
        state = write_record(state, %{state.record | accepted: {from, offer.epoch}})

        claim = %{
          state.claim
          | stage: :accepted,
            giver: from,
            epoch: offer.epoch,
            fence: offer.fence
        }

        send_to(state, from, %Message.Accept{repo: state.prefix, epoch: offer.epoch})
        schedule_query(%{state | claim: claim})

      {:error, reason} ->
        end_claim(state, {:not_synced, reason})
    end
  end

  defp receive_offer(state, _from, _offer), do: state

  # The commits up to the fence, by pack or from the remote, and a fence
  # that names this writer at that epoch.
  defp sync(state, from, %Message.Offer{epoch: epoch, fence: fence, pack: pack}) do
    main = state.config.main

    synced =
      case pack do
        nil ->
          with {:ok, _ref} <- fetched(state, main), do: GitRepo.resolve(state.git_repo, fence)

        pack ->
          file =
            Path.join([
              state.git_repo.path,
              ".git",
              "gitstore-#{System.unique_integer([:positive])}.pack"
            ])

          try do
            File.write!(file, pack)
            GitRepo.unpack(state.git_repo, file, {peer_ref(state, from), fence})
          after
            File.rm(file)
          end
      end

    with {:ok, _} <- synced,
         {:ok, log} <- GitRepo.log(state.git_repo, fence),
         [{^fence, message}] <- Enum.take(log, 1),
         %{holder: holder, epoch: ^epoch} <- History.entry(message),
         true <- holder == writer(state) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :bad_fence}
    end
  end

  defp peer_ref(state, from), do: "refs/remotes/peer/#{from}/#{state.config.main}"

  # After a restart: the fence of an accepted offer, where it was fetched.
  defp fence_of(state, giver, epoch) do
    me = writer(state)

    [peer_ref(state, giver), remote_ref(state, state.config.main)]
    |> Enum.find_value(fn ref ->
      case History.holder(state.git_repo, ref) do
        {:ok, %Token{holder: ^me, epoch: ^epoch, fence: fence}} -> fence
        _other -> nil
      end
    end)
  end

  defp receive_grant(state, from, epoch) do
    me = writer(state)

    case {state.record, state.claim} do
      {%Record{accepted: {^from, ^epoch}}, %{fence: fence}} when is_binary(fence) ->
        take(state, from, epoch, fence)

      # A grant again: the confirmation was lost.
      {%Record{token: %Token{holder: ^me, epoch: ^epoch}}, _claim} ->
        tap(state, &send_to(&1, from, %Message.Granted{repo: &1.prefix, epoch: epoch}))

      _other ->
        state
    end
  end

  # This writer holds the token from the fence: main moves there.
  defp take(state, from, epoch, fence) do
    :ok =
      lock(state, fn ->
        with :ok <- GitRepo.reset_branch(state.git_repo, state.config.main, fence),
             do: to_main(state)
      end)

    token = %Token{repo: state.prefix, holder: writer(state), epoch: epoch, fence: fence}
    state = write_record(state, %{state.record | token: token, accepted: nil})
    send_to(state, from, %Message.Granted{repo: state.prefix, epoch: epoch})
    Consensus.publish(state.service, state.prefix, {:holder, token.holder, epoch})

    for {from, _sensibility, timer} <- state.claim.waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, {:ok, :main})
    end

    # What this writer wrote on its branch meanwhile.
    if integrate_mode(state) == :auto, do: send(self(), {:integrate, writer(state)})
    announce_main(%{state | claim: nil, refusal: nil})
  end

  defp receive_cancelled(state, from, epoch) do
    case state.claim do
      %{stage: :accepted, giver: ^from, epoch: ^epoch} -> end_claim(state, :refused)
      %{stage: :sent, to: to} when to in [from, :broadcast] -> end_claim(state, :refused)
      _other -> state
    end
  end

  defp schedule_query(state) do
    Process.send_after(self(), {:query_grant, state.claim.id}, state.config.claim_ttl)
    state
  end

  ###
  ### The holder's side
  ###

  defp receive_claim(state, claimant, have) do
    cond do
      claimant == claimed_by(state) ->
        state

      not holds?(state) ->
        hint = hint(state)

        message = %Message.NotHolder{
          repo: state.prefix,
          holder: hint && hint.holder,
          epoch: hint && hint.epoch
        }

        tap(state, &send_to(&1, claimant, message))

      state.asking != nil ->
        tap(state, &send_to(&1, claimant, %Message.Refused{repo: &1.prefix}))

      true ->
        decide(state, claimant, have)
    end
  end

  # The release policy's answer to a claim.
  defp decide(state, claimant, have) do
    case policy(state, claimant) do
      :accept ->
        handover(state, claimant, have)

      {:ask, ref} ->
        Consensus.register_answer(state.service, ref)
        timer = Process.send_after(self(), {:answer_timeout, ref}, state.config.answer_timeout)
        Consensus.publish(state.service, state.prefix, {:claimed, claimant, ref})
        %{state | asking: %{claimant: claimant, have: have, ref: ref, timer: timer}}

      :refuse ->
        tap(state, &send_to(&1, claimant, %Message.Refused{repo: &1.prefix}))
    end
  end

  # The holder this writer's main names, or the one it gave the token to.
  defp hint(state) do
    case {state.record.given, state.handing, holder(state)} do
      {_given, %{to: to, epoch: epoch}, _history} ->
        %{holder: to, epoch: epoch}

      {{to, epoch}, nil, _history} ->
        %{holder: to, epoch: epoch}

      {nil, nil, %Token{holder: holder, epoch: epoch}} ->
        if holder != writer(state), do: %{holder: holder, epoch: epoch}

      {nil, nil, nil} ->
        nil
    end
  end

  defp policy(state, claimant) do
    case state.config.release_policy.(state.prefix, claimant) do
      answer when answer in [:accept, :refuse] -> answer
      {:ask, ref} when is_reference(ref) -> {:ask, ref}
      other -> raise "release_policy returned #{inspect(other)}"
    end
  rescue
    exception ->
      Logger.error("release_policy failed, refusing: " <> Exception.message(exception))
      :refuse
  end

  # The fence, the commits up to it, the offer: from here on this writer
  # writes its writer branch.
  defp handover(state, claimant, have) do
    %Token{epoch: n} = state.record.token
    epoch = n + 1
    author = author(state)

    with {module, opts} <- Consensus.transport_to(state.service, claimant),
         {:ok, fence} <-
           lock(state, fn ->
             with :ok <- to_main(state),
                  {:ok, fence} <- History.handover(state.git_repo, claimant, epoch, author),
                  :ok <- to_writer(state),
                  do: {:ok, fence}
           end) do
      state = %{state | handing: %{to: claimant, epoch: epoch, fence: fence}}

      with {:ok, pack} <- commits(state, module.carries(), have, fence),
           offer = %Message.Offer{repo: state.prefix, epoch: epoch, fence: fence, pack: pack},
           :ok <- module.send(opts, claimant, offer) do
        Process.send_after(self(), {:offer_timeout, epoch}, state.config.offer_timeout)
        state
      else
        error ->
          Logger.warning("offer of #{state.prefix} to #{claimant} failed: #{inspect(error)}")

          state
          |> keep(epoch + 1)
          |> tap(&send_to(&1, claimant, %Message.Refused{repo: &1.prefix}))
      end
    else
      nil ->
        tap(state, &send_to(&1, claimant, %Message.Refused{repo: &1.prefix}))

      {:error, reason} ->
        Logger.error("handover of #{state.prefix} to #{claimant} failed: #{inspect(reason)}")
        tap(state, &send_to(&1, claimant, %Message.Refused{repo: &1.prefix}))
    end
  end

  # This repository is the git server: the claimant fetches from it.
  defp commits(%{config: %{remote: nil}}, :git_remote, _have, _fence), do: {:ok, nil}

  defp commits(state, :git_remote, _have, _fence) do
    with :ok <-
           GitRepo.push_branch(
             state.git_repo,
             state.config.main,
             state.config.remote,
             git_opts(state)
           ),
         do: {:ok, nil}
  end

  defp commits(state, :pack, have, fence) do
    file =
      Path.join([
        state.git_repo.path,
        ".git",
        "gitstore-#{System.unique_integer([:positive])}.pack"
      ])

    try do
      with {:ok, _count} <- GitRepo.pack(state.git_repo, {have, fence}, file),
           do: File.read(file)
    after
      File.rm(file)
    end
  end

  defp receive_accept(state, from, epoch) do
    case {state.handing, state.record.given} do
      {%{to: ^from, epoch: ^epoch}, _given} ->
        # Gives up the token, then grants it: never two holders.
        state = write_record(state, %{state.record | token: nil, given: {from, epoch}})
        state = %{state | handing: nil}
        send_to(state, from, %Message.Grant{repo: state.prefix, epoch: epoch})
        Consensus.publish(state.service, state.prefix, {:holder, from, epoch})
        state

      {_handing, {^from, ^epoch}} ->
        tap(state, &send_to(&1, from, %Message.Grant{repo: &1.prefix, epoch: epoch}))

      _other ->
        tap(state, &send_to(&1, from, %Message.Cancelled{repo: &1.prefix, epoch: epoch}))
    end
  end

  # The offer went unanswered: the token stays here, at the next epoch.
  defp keep(state, epoch) do
    author = author(state)

    {:ok, kept} =
      lock(state, fn ->
        with :ok <- to_main(state), do: History.keep(state.git_repo, writer(state), epoch, author)
      end)

    token = %Token{repo: state.prefix, holder: writer(state), epoch: epoch, fence: kept}
    state = write_record(state, %{state.record | token: token})
    Consensus.publish(state.service, state.prefix, {:holder, token.holder, epoch})
    announce_main(%{state | handing: nil})
  end

  ###
  ### Messages and timers
  ###

  @impl GenServer
  def handle_info({Message, from, message}, state) do
    if from == writer(state),
      do: noreply(state),
      else: noreply(receive_message(state, from, message))
  end

  def handle_info({:claim_wait, from}, %{claim: %{waiters: waiters} = claim} = state) do
    case List.keytake(waiters, from, 0) do
      {{^from, sensibility, _timer}, rest} ->
        reason = if claim.to == :broadcast, do: :unreachable, else: :pending
        GenServer.reply(from, answer_for(state, sensibility, reason))
        noreply(%{state | claim: %{claim | waiters: rest}})

      nil ->
        noreply(state)
    end
  end

  def handle_info({:claim_quiet, id}, %{claim: %{id: id, to: :broadcast, stage: :sent}} = state),
    do: noreply(end_claim(state, :unreachable))

  def handle_info({:claim_expire, id}, %{claim: %{id: id, stage: :sent}} = state),
    do: noreply(end_claim(state, :unreachable))

  def handle_info({:query_grant, id}, %{claim: %{id: id, stage: :accepted} = claim} = state) do
    send_to(state, claim.giver, %Message.GrantQuery{repo: state.prefix, epoch: claim.epoch})
    noreply(schedule_query(state))
  end

  def handle_info({:answer_timeout, ref}, %{asking: %{ref: ref} = asking} = state) do
    Consensus.unregister_answer(state.service, ref)
    send_to(state, asking.claimant, %Message.Refused{repo: state.prefix})
    noreply(%{state | asking: nil})
  end

  def handle_info({:offer_timeout, epoch}, %{handing: %{epoch: epoch}} = state),
    do: noreply(keep(state, epoch + 1))

  def handle_info({:integrate, writer}, state) do
    if holds?(state), do: noreply(elem(integrate(state, writer), 1)), else: noreply(state)
  end

  def handle_info(:timeout, state) do
    if state.claim == nil and state.asking == nil and state.handing == nil,
      do: {:stop, :normal, state},
      else: noreply(state)
  end

  def handle_info(_stale, state), do: noreply(state)

  @impl GenServer
  def handle_cast({:committed, path}, state), do: noreply(committed(state, path))

  defp receive_message(state, from, %Message.Written{} = written),
    do: receive_written(state, from, written)

  defp receive_message(state, from, %Message.Claim{have: have}),
    do: receive_claim(state, from, have)

  defp receive_message(state, from, %Message.NotHolder{holder: hint, epoch: epoch}) do
    state = reachable(state, from)

    if holds?(state) and is_integer(epoch) and epoch > state.record.token.epoch,
      do: stale(state, nil),
      else: receive_not_holder(state, from, hint)
  end

  defp receive_message(state, from, %Message.Refused{}),
    do: state |> reachable(from) |> receive_refused(from)

  defp receive_message(state, from, %Message.Offer{} = offer),
    do: receive_offer(state, from, offer)

  defp receive_message(state, from, %Message.Accept{epoch: e}), do: receive_accept(state, from, e)
  defp receive_message(state, from, %Message.Grant{epoch: e}), do: receive_grant(state, from, e)

  defp receive_message(state, from, %Message.GrantQuery{epoch: e}),
    do: receive_grant_query(state, from, e)

  defp receive_message(state, from, %Message.Granted{epoch: e}),
    do: receive_granted(state, from, e)

  defp receive_message(state, from, %Message.Cancelled{epoch: e}),
    do: receive_cancelled(state, from, e)

  defp receive_refused(%{claim: %{stage: :sent, to: to}} = state, from)
       when to in [from, :broadcast],
       do: end_claim(state, :refused)

  defp receive_refused(state, _from), do: state

  # The claimant accepted and has no grant: as an accept while handing it
  # over, the grant again once given, cancelled otherwise.
  defp receive_grant_query(state, from, epoch), do: receive_accept(state, from, epoch)

  defp receive_granted(state, from, epoch) do
    case state.record.given do
      {^from, ^epoch} -> write_record(state, %{state.record | given: nil})
      _other -> state
    end
  end

  ###
  ### Integration, following main, announcing writes
  ###

  defp integrate_mode(%{config: %{integrate: fun}, prefix: prefix}) when is_function(fun, 1),
    do: fun.(prefix)

  defp integrate_mode(%{config: %{integrate: mode}}), do: mode

  # The holder applies `writer`'s branch to main, up to a conflict.
  defp integrate(state, writer) do
    with nil <- state.conflicts[writer],
         {:ok, ref} <- source(state, writer) do
      ctx = %{
        git_repo: state.git_repo,
        layout: Guard.layout(state.config, state.prefix),
        main: state.config.main,
        epoch: state.record.token.epoch,
        writer: writer
      }

      result = lock(state, fn -> with :ok <- to_main(state), do: Integration.run(ctx, ref) end)
      integrated(state, writer, result)
    else
      {:error, reason} -> {{:error, reason}, state}
      {sha, paths} -> {{:error, {:conflict, sha, paths}}, state}
    end
  end

  defp integrated(state, writer, {:ok, applied}) do
    {{:ok, applied}, published(state, writer, applied)}
  end

  defp integrated(state, writer, {:conflict, sha, paths, applied}) do
    state = published(state, writer, applied)
    Consensus.publish(state.service, state.prefix, {:conflict, writer, sha, paths})
    state = %{state | conflicts: Map.put(state.conflicts, writer, {sha, paths})}
    {{:error, {:conflict, sha, paths}}, state}
  end

  defp integrated(state, _writer, {:error, reason}), do: {{:error, reason}, state}

  defp published(state, _writer, []), do: state

  defp published(state, writer, applied) do
    {_original, last} = List.last(applied)
    Consensus.publish(state.service, state.prefix, {:integrated, writer, last})
    announce_main(state)
  end

  # Where `writer`'s branch is here: received last, this writer's own, or
  # fetched from the remote.
  defp source(state, writer) do
    branch = state.config.branch_name.(writer)

    cond do
      ref = state.sources[writer] ->
        {:ok, ref}

      writer == writer(state) ->
        {:ok, "refs/heads/" <> branch}

      true ->
        fetched(state, branch)
    end
  end

  # Where `branch` of the remote is here, once fetched: with no remote, this
  # repository is the git server, and others push their branches to it.
  defp fetched(%{config: %{remote: nil}} = state, branch) do
    ref = remote_ref(state, branch)

    case GitRepo.resolve(state.git_repo, ref) do
      {:ok, _sha} -> {:ok, ref}
      error -> error
    end
  end

  defp fetched(state, branch) do
    with {:ok, _sha} <-
           GitRepo.fetch_ref(state.git_repo, state.config.remote, branch, git_opts(state)),
         do: {:ok, remote_ref(state, branch)}
  end

  defp remote_ref(%{config: %{remote: nil}}, branch), do: "refs/heads/" <> branch
  defp remote_ref(state, branch), do: "refs/remotes/#{state.config.remote}/#{branch}"

  # The consumer merged by hand, or dropped the commit: a commit on main
  # says so, and integration goes on.
  defp resolve(state, writer, commit, how) do
    ctx = %{git_repo: state.git_repo, writer: writer, epoch: state.record.token.epoch}

    message =
      "consensus: #{how} #{writer}/#{commit}"
      |> GitRepo.with_trailers(
        Integration.trailers(ctx, commit) ++ [{"GitStore-Resolved", Atom.to_string(how)}]
      )

    case lock(state, fn ->
           with :ok <- to_main(state),
                do: GitRepo.commit_empty(state.git_repo, message, author(state))
         end) do
      {:ok, _sha} ->
        state = %{state | conflicts: Map.delete(state.conflicts, writer)}
        integrate(announce_main(state), writer)

      error ->
        {error, state}
    end
  end

  defp receive_written(state, from, %Message.Written{base: base} = written) do
    state = if base, do: %{state | known: Map.put(state.known, from, base)}, else: state
    on_written(state, from, written)
  end

  defp on_written(state, from, %Message.Written{ref: ref, writer: writer} = written) do
    main_ref = "refs/heads/" <> state.config.main
    branch_ref = "refs/heads/" <> state.config.branch_name.(writer)

    cond do
      ref == main_ref and holds?(state) ->
        check_stale(state, from, written)

      ref == main_ref and state.handing == nil ->
        follow(state, from, written)

      ref == branch_ref and holds?(state) and writer != writer(state) ->
        branch_written(state, from, writer, written)

      true ->
        state
    end
  end

  # The holder has `writer`'s branch: integrated now when :auto.
  defp branch_written(state, from, writer, written) do
    case received(state, from, state.config.branch_name.(writer), written) do
      {:ok, local} ->
        state = %{state | sources: Map.put(state.sources, writer, local)}
        if integrate_mode(state) == :auto, do: elem(integrate(state, writer), 1), else: state

      :error ->
        state
    end
  end

  # The commits of a written branch, here: by its pack, kept as
  # refs/remotes/peer/<from>/<branch>, or fetched from the remote.
  defp received(state, _from, branch, %Message.Written{pack: nil}) do
    case fetched(state, branch) do
      {:ok, ref} -> {:ok, ref}
      _error -> :error
    end
  end

  # A pack is indexed only when this writer has its base.
  defp received(state, from, branch, %Message.Written{sha: sha, base: base, pack: pack}) do
    ref = "refs/remotes/peer/#{from}/#{branch}"

    if base == nil or match?({:ok, _}, GitRepo.resolve(state.git_repo, base)) do
      with_file(state, pack, fn file ->
        case GitRepo.unpack(state.git_repo, file, {ref, sha}) do
          {:ok, _objects} -> {:ok, ref}
          _error -> :error
        end
      end)
    else
      :error
    end
  end

  # A writer without the token moves its main to the holder's, then
  # rebuilds its branch on it, dropping what was integrated.
  defp follow(state, from, written) do
    me = writer(state)

    with {:ok, ref} <- received(state, from, state.config.main, written),
         {:ok, []} <- GitRepo.commits(state.git_repo, ref, state.config.main),
         true <- not same?(state, ref, state.config.main) or not on_main?(state) do
      before = branch_tip(state)

      result =
        lock(state, fn ->
          with :ok <- GitRepo.reset_branch(state.git_repo, state.config.main, ref),
               do: rebuild(state)
        end)

      case result do
        {:error, {:conflict, sha, paths, _left}} ->
          Consensus.publish(state.service, state.prefix, {:conflict, me, sha, paths})

        _other ->
          :ok
      end

      if branch_tip(state) != before, do: announce_branch(state), else: state
    else
      # Not behind the holder's main: a stale holder's case (22.8).
      _other -> state
    end
  end

  # Nothing to follow when main is there already, and the writer branch on
  # it (or none).
  defp same?(state, a, b),
    do: GitRepo.resolve(state.git_repo, a) == GitRepo.resolve(state.git_repo, b)

  defp on_main?(state) do
    case GitRepo.commits(state.git_repo, "refs/heads/" <> branch(state), state.config.main) do
      {:ok, []} -> true
      {:ok, _main_ahead} -> false
      {:error, _no_branch} -> true
    end
  end

  defp rebuild(state) do
    branch = branch(state)

    with {:ok, _tip} <- GitRepo.resolve(state.git_repo, "refs/heads/" <> branch),
         {:ok, git_repo} <- writer_checkout(state),
         {:ok, ^branch} <- GitRepo.current_branch(git_repo.path) do
      ctx = %{
        git_repo: state.git_repo,
        layout: Guard.layout(state.config, state.prefix),
        main: state.config.main,
        writer: writer(state)
      }

      {:ok, done, _renames} = Integration.integrated(ctx, "refs/heads/" <> branch)

      GitRepo.rebuild(
        git_repo,
        state.config.main,
        &MapSet.member?(done, Integration.identity(state.git_repo, &1)),
        &Integration.origin(state.git_repo, &1)
      )
    else
      _no_branch -> :ok
    end
  end

  # The checkout of the writer branch: the worktree, or this one.
  defp writer_checkout(state) do
    case worktree(state) do
      nil ->
        {:ok, state.git_repo}

      path ->
        if File.exists?(Path.join(path, ".git")), do: {:ok, %GitRepo{path: path}}, else: :none
    end
  end

  defp branch_tip(state) do
    case GitRepo.resolve(state.git_repo, "refs/heads/" <> branch(state)) do
      {:ok, sha} -> sha
      _none -> nil
    end
  end

  defp ahead(state) do
    case GitRepo.commits(state.git_repo, state.config.main, "refs/heads/" <> branch(state)) do
      {:ok, commits} -> length(commits)
      _none -> 0
    end
  end

  # The adapter committed at `path` (GitStore.Consensus.committed/3).
  defp committed(state, path) do
    main = state.config.main
    branch = branch(state)

    case GitRepo.current_branch(path) do
      {:ok, ^main} -> if holds?(state), do: announce_main(state), else: state
      {:ok, ^branch} -> announce_branch(state)
      _other -> state
    end
  end

  defp announce_main(state, force? \\ false) do
    case GitRepo.resolve(state.git_repo, state.config.main) do
      {:ok, sha} when sha != state.announced or force? ->
        case announce(state, state.config.main, sha, &Map.get(state.known, &1), []) do
          :ok -> %{state | announced: sha}
          :refused -> remote_stale(%{state | announced: sha})
        end

      _same ->
        state
    end
  end

  defp announce_branch(state) do
    branch = branch(state)

    case GitRepo.resolve(state.git_repo, "refs/heads/" <> branch) do
      {:ok, sha} -> tap(state, &announce(&1, branch, sha, fn _to -> have(&1) end, force: true))
      _none -> state
    end
  end

  # On each transport: pushed then announced for a :git_remote one; for a
  # :pack one, sent to each writer it reaches with the pack since what that
  # writer has (`base_of`), or of everything when unknown.
  defp announce(state, branch, sha, base_of, push_opts) do
    written = %Message.Written{
      repo: state.prefix,
      ref: "refs/heads/" <> branch,
      sha: sha,
      writer: writer(state)
    }

    Consensus.publish(state.service, state.prefix, {:written, written.ref, sha, written.writer})

    results =
      for {module, opts} <- Consensus.config(state.service).transports do
        case module.carries() do
          :git_remote -> push_announce(state, module, opts, branch, written, push_opts)
          :pack -> pack_announce(state, module, opts, written, base_of)
        end
      end

    if :refused in results, do: :refused, else: :ok
  end

  # The git server itself: nothing to push.
  defp push_announce(%{config: %{remote: nil}} = state, module, opts, _branch, written, _push),
    do: module.broadcast(opts, state.prefix, written)

  defp push_announce(state, module, opts, branch, written, push_opts) do
    if Map.has_key?(state.git_repo.remotes, state.config.remote) do
      case GitRepo.push_branch(
             state.git_repo,
             branch,
             state.config.remote,
             push_opts ++ git_opts(state)
           ) do
        :ok ->
          module.broadcast(opts, state.prefix, written)

        # main refused: someone else wrote it, a takeover maybe.
        {:error, _reason} when push_opts == [] ->
          :refused

        {:error, _reason} ->
          :ok
      end
    else
      :ok
    end
  end

  defp pack_announce(state, module, opts, %Message.Written{sha: sha} = written, base_of) do
    for to <- module.reachable(opts) do
      base = base_of.(to)
      module.send(opts, to, %{written | base: base, pack: pack(state, base, sha)})
    end

    :ok
  end

  defp pack(state, base, sha) do
    with_file(state, nil, fn file ->
      with {:ok, _count} <- GitRepo.pack(state.git_repo, {base, sha}, file),
           {:ok, pack} <- File.read(file),
           do: pack,
           else: (_error -> nil)
    end)
  end

  # A temporary file in the repository's git directory, with `content`.
  defp with_file(state, content, fun) do
    file =
      Path.join([
        state.git_repo.path,
        ".git",
        "gitstore-#{System.unique_integer([:positive])}.pack"
      ])

    try do
      if content, do: File.write!(file, content)
      fun.(file)
    after
      File.rm(file)
    end
  end

  ###
  ### Takeover and the stale holder
  ###

  defp clock(state), do: state.config.clock.()

  # A claim found the holder `main` names unreachable: the first time is
  # kept, and the consumer told once the takeover delay has passed.
  defp unreachable(state) do
    case holder(state) do
      %Token{holder: holder} when holder != nil ->
        state =
          if state.record.unreachable_since,
            do: state,
            else: write_record(state, %{state.record | unreachable_since: clock(state)})

        since = state.record.unreachable_since

        if takeover_due?(state),
          do: Consensus.publish(state.service, state.prefix, {:takeover_possible, holder, since})

        state

      nil ->
        state
    end
  end

  # The holder answered: it is not lost.
  defp reachable(state, from) do
    case {state.record.unreachable_since, holder(state)} do
      {nil, _holder} ->
        state

      {_since, %Token{holder: ^from}} ->
        write_record(state, %{state.record | unreachable_since: nil})

      _other ->
        state
    end
  end

  defp takeover_due?(%{record: %{unreachable_since: nil}}), do: false

  defp takeover_due?(state) do
    DateTime.diff(clock(state), state.record.unreachable_since, :millisecond) >=
      state.config.takeover_after
  end

  defp takeover(state) do
    cond do
      holds?(state) ->
        {:error, :holder}

      holder(state) == nil ->
        {:error, :no_holder}

      not takeover_due?(state) ->
        {:error, :too_early}

      true ->
        %Token{holder: old} = holder(state)
        epoch = highest_epoch(state) + 1
        author = author(state)

        {:ok, fence} =
          lock(state, fn ->
            with :ok <- to_main(state),
                 do: History.take_over(state.git_repo, writer(state), epoch, old, author)
          end)

        token = %Token{repo: state.prefix, holder: writer(state), epoch: epoch, fence: fence}

        record = %{state.record | token: token, accepted: nil, unreachable_since: nil}
        state = write_record(state, record)
        Consensus.publish(state.service, state.prefix, {:holder, token.holder, epoch})
        {:ok, token, announce_main(%{state | claim: nil, refusal: nil})}
    end
  end

  defp highest_epoch(state) do
    [holder(state), state.record.token]
    |> Enum.map(&(&1 && &1.epoch))
    |> Kernel.++(for {_writer, epoch} <- [state.record.given, state.record.accepted], do: epoch)
    |> Enum.reject(&is_nil/1)
    |> Enum.max(fn -> 0 end)
  end

  # A main announced while this writer holds the token: whose is it?
  defp check_stale(state, from, %Message.Written{pack: pack} = written) do
    with {:ok, ref} <- received(state, from, state.config.main, written),
         {:ok, %Token{} = theirs} <- History.holder(state.git_repo, ref),
         true <- loses?(state, theirs, pack == nil) do
      stale(state, ref)
    else
      _holds -> state
    end
  end

  # A higher epoch wins; at one epoch, the takeover the git server got first
  # (`server?`: read from it), else the smaller writer id.
  defp loses?(
         %{record: %{token: %Token{epoch: mine}}} = state,
         %Token{holder: holder, epoch: theirs},
         server?
       ) do
    holder != writer(state) and
      (theirs > mine or (theirs == mine and (server? or holder < writer(state))))
  end

  # main refused at the remote: fetched, a stale holder maybe.
  defp remote_stale(%{config: %{remote: nil}} = state), do: state

  defp remote_stale(state) do
    with {:ok, _sha} <-
           GitRepo.fetch_ref(
             state.git_repo,
             state.config.remote,
             state.config.main,
             git_opts(state)
           ),
         ref = "refs/remotes/#{state.config.remote}/#{state.config.main}",
         {:ok, %Token{} = theirs} <- History.holder(state.git_repo, ref),
         true <- loses?(state, theirs, true) do
      stale(state, ref)
    else
      _other ->
        Logger.error("push of main of #{state.prefix} refused, its holder not found stale")
        state
    end
  end

  # This writer's token was taken over: its commits on main since the last
  # one `ref` (the new holder's main) has, or since its own fence when
  # unknown, go to its writer branch, rebuilt on main; main is reset.
  # Nothing is lost: what its writer branch had of its own is kept at
  # refs/gitstore/stale/<epoch>.
  defp stale(state, ref) do
    %Token{epoch: epoch, fence: fence} = state.record.token
    me = writer(state)
    branch = "refs/heads/" <> branch(state)

    result =
      lock(state, fn ->
        {:ok, old} = GitRepo.resolve(state.git_repo, state.config.main)
        keep_branch(state, branch, epoch)

        with :ok <- ensure_branch(state),
             {:ok, checkout} <- writer_git_repo(state),
             :ok <- GitRepo.reset_branch(checkout, branch(state), old),
             :ok <- GitRepo.reset_branch(state.git_repo, state.config.main, ref || fence),
             :ok <- to_writer(state),
             do: rebuild(state)
      end)

    case result do
      {:error, {:conflict, sha, paths, _left}} ->
        Consensus.publish(state.service, state.prefix, {:conflict, me, sha, paths})

      _other ->
        :ok
    end

    state = write_record(state, %{state.record | token: nil, given: nil})
    Consensus.publish(state.service, state.prefix, {:token_lost, epoch})
    announce_branch(%{state | handing: nil, asking: nil})
  end

  defp keep_branch(state, branch, epoch) do
    with {:ok, sha} <- GitRepo.resolve(state.git_repo, branch),
         {:ok, [_ | _]} <- GitRepo.commits(state.git_repo, state.config.main, branch) do
      ref = "refs/gitstore/stale/#{epoch}"
      {:ok, repo} = Egit.open(state.git_repo.path)
      Egit.run(repo, :ref_set, [ref, sha, true])
    end
  end

  # The writer branch's checkout, its worktree made if absent.
  defp writer_git_repo(state) do
    case worktree(state) do
      nil ->
        {:ok, state.git_repo}

      path ->
        with :ok <- to_writer(state), do: {:ok, %GitRepo{path: path}}
    end
  end

  ###
  ### The repository
  ###

  defp ok_nil(:ok), do: {:ok, nil}
  defp ok_nil(error), do: error

  defp worktree(%{config: %{writer_checkout: {:worktree, fun}}, prefix: prefix}), do: fun.(prefix)
  defp worktree(_state), do: nil

  # A record, or a holder in main's history: a repository nobody ever held
  # is written as before.
  defp under_consensus?(state), do: state.record != %Record{} or holder(state) != nil

  defp holds?(state), do: state.record.token != nil and state.handing == nil

  defp writer(state), do: state.config.writer
  defp branch(state), do: state.config.branch_name.(writer(state))

  defp holder(state) do
    case History.holder(state.git_repo, state.config.main) do
      {:ok, token} -> token
      {:error, _reason} -> nil
    end
  end

  defp have(state) do
    case GitRepo.resolve(state.git_repo, state.config.main) do
      {:ok, sha} -> sha
      {:error, _reason} -> nil
    end
  end

  defp author(state) do
    case Utils.adapter_meta(state.config.repo) do
      %{author: {_name, _email} = author} -> [author: author]
      _none -> []
    end
  end

  defp git_opts(%{config: %{git_opts: fun}, prefix: prefix}) when is_function(fun, 1),
    do: fun.(prefix)

  defp git_opts(%{config: %{git_opts: opts}}), do: opts

  defp reload(state) do
    {:ok, record} = Record.read(state.git_repo)
    %{state | record: record}
  end

  defp write_record(state, record) do
    :ok = Record.write(state.git_repo, record)
    %{state | record: record}
  end

  defp send_to(state, to, message) do
    case Consensus.send(state.service, to, message) do
      :ok -> :ok
      {:error, :not_connected} -> :ok
    end
  end

  # Moves of the checkout and commits on main hold the Ecto repo's
  # transaction lock, as a transaction's commit does.
  defp lock(state, fun) do
    case state.config.repo.transaction(fun) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp to_main(%{config: %{writer_checkout: {:worktree, _fun}}}), do: :ok

  defp to_main(state) do
    main = state.config.main

    case GitRepo.current_branch(state.git_repo.path) do
      {:ok, ^main} -> :ok
      _other -> GitRepo.checkout_branch(state.git_repo, main)
    end
  end

  defp to_writer(%{config: %{writer_checkout: {:worktree, fun}}} = state) do
    path = fun.(state.prefix)

    if File.exists?(Path.join(path, ".git")) do
      :ok
    else
      # libgit2 makes the worktree's directory, not its parents.
      with :ok <- ensure_branch(state),
           :ok <- File.mkdir_p(Path.dirname(path)),
           do: GitRepo.add_worktree(state.git_repo, branch(state), path)
    end
  end

  defp to_writer(state) do
    branch = branch(state)

    case GitRepo.current_branch(state.git_repo.path) do
      {:ok, ^branch} ->
        :ok

      _other ->
        with :ok <- ensure_branch(state), do: GitRepo.checkout_branch(state.git_repo, branch)
    end
  end

  defp ensure_branch(state) do
    case GitRepo.create_branch(state.git_repo, branch(state), state.config.main) do
      :ok -> :ok
      {:error, {:exists, _branch}} -> :ok
      error -> error
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp reply(reply, state), do: {:reply, reply, state, state.config.idle_timeout}
  defp noreply(state), do: {:noreply, state, state.config.idle_timeout}
end
