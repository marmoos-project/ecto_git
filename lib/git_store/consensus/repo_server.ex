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
  alias GitStore.Consensus.History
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
        handing: nil
      }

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
        reply({:ok, token}, reload(state))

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
      branch: branch(state)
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
    for {from, sensibility, timer} <- claim.waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, answer_for(state, sensibility, reason))
    end

    state =
      if claim.stage == :accepted,
        do: write_record(state, %{state.record | accepted: nil}),
        else: state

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
          with {:ok, _sha} <-
                 GitRepo.fetch_ref(state.git_repo, state.config.remote, main, git_opts(state)),
               do: GitRepo.resolve(state.git_repo, fence)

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

    [peer_ref(state, giver), "refs/remotes/#{state.config.remote}/#{state.config.main}"]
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

    %{state | claim: nil, refusal: nil}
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
    %{state | handing: nil}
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

  def handle_info(:timeout, state) do
    if state.claim == nil and state.asking == nil and state.handing == nil,
      do: {:stop, :normal, state},
      else: noreply(state)
  end

  def handle_info(_stale, state), do: noreply(state)

  defp receive_message(state, from, %Message.Claim{have: have}),
    do: receive_claim(state, from, have)

  defp receive_message(state, from, %Message.NotHolder{holder: hint}),
    do: receive_not_holder(state, from, hint)

  defp receive_message(state, from, %Message.Refused{}), do: receive_refused(state, from)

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
