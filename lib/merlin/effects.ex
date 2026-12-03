defmodule Merlin.Effects do
  @moduledoc """
  Turns a rule's resolved actions into things that happen -- or, in dry-run,
  into a log line and nothing else.

  ## dry_run

  Three lines of behaviour and the highest-value operational feature in the
  whole rewrite. With `dry_run: true` every outbound effect is logged and
  discarded, so the daemon can run against the live broker for days, making
  real decisions about the real house, without touching a single device.

  That is what converts a big-bang cutover from a leap of faith into a
  rehearsed procedure: you get to read what it *would* have done before it
  does anything. Three of the Python's rules have never fired in production
  (the intruder alert, lights-off-when-away, and phone location ingest), so
  their first live execution will be against this rewrite -- and dry-run is
  how that happens somewhere other than the actual lights.

  ## Values are resolved before dispatch, not during

  An action's expression is evaluated in the rule's own context, at the moment
  it fires, and the *resolved* effect is what reaches here. Resolving later
  would read whatever the world happened to look like once the I/O got round
  to running, which is a race that only shows up under load.
  """

  require Logger

  alias Merlin.{Expr, World}
  alias Merlin.Effects.Tap

  @type effect ::
          {:set_group, atom(), term()}
          | {:publish, binary(), binary(), keyword()}
          | {:publish_fact, binary(), Merlin.Path.t(), keyword()}
          | {:set_fact, Merlin.Path.t(), term()}
          | {:log, atom(), binary()}
          | {:notify, atom(), binary()}

  @doc """
  Resolve a rule's actions against an evaluation environment.

  Returns `{:ok, effects}` or `{:skip, reason}` -- the latter when a value
  evaluates to `:unknown`, because acting on a value we do not have is exactly
  the failure mode three-valued logic exists to prevent.
  """
  @spec resolve([Merlin.Rule.action()], Expr.env(), map()) ::
          {:ok, [effect()]} | {:skip, term()}
  def resolve(actions, env, groups) do
    Enum.reduce_while(actions, {:ok, []}, fn action, {:ok, acc} ->
      case resolve_action(action, env, groups) do
        {:ok, effect} -> {:cont, {:ok, acc ++ [effect]}}
        {:skip, _} = skip -> {:halt, skip}
      end
    end)
  end

  @doc """
  Perform the effects, or log them if `dry_run?` is true.

  Returns the effects performed, so a caller (and the smoke tier) can assert
  on what happened rather than inferring it.

  Options:

    * `:rule`    -- the rule id that produced these, for the log suffix
    * `:source`  -- who caused it, overriding `:rule`. `{:rule, id}` or
      `{:operator, who}`. An operator command passed as `rule: :tui` would
      write a lie into the log; this is how it says what it actually was.
    * `:dry_run` -- override the daemon's setting for these effects only
    * `:cause`   -- causal opts from the change that triggered the rule

  Every effect's fate is reported to `Merlin.Effects.Tap`.
  """
  @spec perform([effect()], keyword()) :: [effect()]
  def perform(effects, opts \\ []) do
    # A test observer, if one is registered. Effects are sent in the order the
    # clause produced them, which is what lets a test assert that the printer
    # emitted OFF *then* ON rather than merely that both happened -- ordering
    # is the entire content of a sequence, and a set-based assertion would
    # pass for a machine that did them backwards.
    case Application.get_env(:merlin, :effects_observer) do
      pid when is_pid(pid) -> send(pid, {:effects, Keyword.get(opts, :rule), effects})
      _ -> :ok
    end

    dry? = Keyword.get(opts, :dry_run, Merlin.Config.dry_run?())
    source = Keyword.get(opts, :source) || rule_source(Keyword.get(opts, :rule))
    # Causal chain, from the change that triggered the rule. Carried through so
    # a fact written in reaction is bounded by the writer's depth guard.
    cause = Keyword.get(opts, :cause, [])

    settling? = Merlin.Settle.settling?()

    Enum.each(effects, fn effect ->
      # The outcome is computed rather than implied by which branch logged.
      # It was always known here and never said; a reader of the log could
      # tell dry-run from held only by the prefix, and could not tell a
      # dispatch that succeeded from one that failed at all.
      outcome =
        cond do
          dry? ->
            Logger.info("[dry-run] #{describe(effect)}#{source_suffix(source)}")
            :dry_run

          settling? and Merlin.Settle.suppresses?(effect) ->
            # Reported, never silent. A settle window you cannot see the
            # workings of is indistinguishable from a daemon that has stopped
            # acting, and the difference matters at 3am. Every held effect
            # names itself, what produced it, and how long is left.
            remaining = Merlin.Settle.remaining_ms()

            Logger.info(
              "[settling #{remaining}ms] held: " <>
                "#{describe(effect)}#{source_suffix(source)}"
            )

            {:held, remaining}

          true ->
            # An effect that WORKED used to be the only outcome that said
            # nothing. Dry-run logged, a settle hold logged, a failure logged
            # -- success alone was silent, so turning dry_run off did not
            # promote the log from decisions to actions, it deleted it. The
            # fortnight of `[dry-run]` lines was the most legible this daemon
            # had ever been, and the reward for trusting it was silence.
            #
            # `Settle.suppresses?/1` is reused rather than a second list of
            # "effects that reach the house" written out here, because two
            # copies of that list is precisely how this codebase's defects get
            # in. It is already the tested definition of outward actuation.
            case do_perform(effect, source, cause) do
              :performed = performed ->
                if Merlin.Settle.suppresses?(effect) and not narrates_itself?(effect) do
                  Logger.info("[live] #{describe(effect)}#{source_suffix(source)}")
                end

                performed

              {:failed, _reason} = failed ->
                # do_perform already logged the reason, which is the part a
                # reader needs and this line does not have.
                failed
            end
        end

      Tap.notify(outcome, effect, source)
    end)

    effects
  end

  @doc "Human-readable rendering of an effect. Used by dry-run logging and diagnostics."
  @spec describe(effect()) :: binary()
  def describe({:set_group, group, value}), do: "set group #{group} -> #{inspect(value)}"
  def describe({:publish, topic, payload, _}), do: "publish #{topic} #{inspect(payload)}"

  def describe({:publish_fact, topic, path, _}),
    do: "publish fact #{Enum.join(path, ".")} -> #{topic}"

  def describe({:set_fact, path, value}),
    do: "set #{Merlin.Path.to_string(path)} -> #{inspect(value)}"

  def describe({:log, level, message}), do: "log #{level}: #{message}"
  def describe({:notify, channel, message}), do: "notify #{channel}: #{message}"

  # Effects whose whole content is a log line already. Logging "[live] notify
  # log: ..." beside the "[notify] ..." the effect itself writes would say the
  # same thing twice and make one event look like two.
  defp narrates_itself?({:notify, _channel, _message}), do: true
  defp narrates_itself?({:log, _level, _message}), do: true
  defp narrates_itself?(_effect), do: false

  # --- resolution -----------------------------------------------------------

  defp resolve_action({:set_group, group, value}, env, groups) do
    with {:ok, v} <- value(value, env) do
      if Map.has_key?(groups, group) do
        {:ok, {:set_group, group, v}}
      else
        # A typo'd group name must not be a silent no-op. It is caught at boot
        # by the validator; this is the belt to that braces.
        {:skip, {:unknown_group, group}}
      end
    end
  end

  defp resolve_action({:publish, topic, payload}, env, _groups) do
    with {:ok, p} <- value(payload, env) do
      {:ok, {:publish, topic, to_payload(p), []}}
    end
  end

  # The options were validated at compile time (`Rule.compile_action/1`), so
  # they travel verbatim; `do_perform/3` and `MQTT.Connection` already take them.
  defp resolve_action({:publish, topic, payload, opts}, env, _groups) do
    with {:ok, p} <- value(payload, env) do
      {:ok, {:publish, topic, to_payload(p), opts}}
    end
  end

  # NOTHING TO RESOLVE, AND THE FACT IS READ AT PERFORM TIME ON PURPOSE. A rule
  # may be evaluated and its effects performed a moment apart; publishing what
  # the fact said at evaluation would put a value on a RETAINED topic that the
  # world has already moved past, and a retained stale value is the longest-lived
  # kind of wrong.
  defp resolve_action({:publish_fact, topic, path, opts}, _env, _groups),
    do: {:ok, {:publish_fact, topic, path, opts}}

  defp resolve_action({:set_fact, path, v}, env, _groups) do
    with {:ok, resolved} <- value(v, env), do: {:ok, {:set_fact, path, resolved}}
  end

  defp resolve_action({:notify, channel, message}, env, _groups) do
    with {:ok, m} <- value(message, env), do: {:ok, {:notify, channel, to_payload(m)}}
  end

  defp resolve_action({:log, level, message}, env, _groups) do
    with {:ok, m} <- value(message, env), do: {:ok, {:log, level, to_payload(m)}}
  end

  defp value({:lit, literal}, _env), do: {:ok, literal}

  defp value({:expr, expr}, env) do
    case Expr.eval(expr, env) do
      :unknown -> {:skip, {:unknown_value, expr.source}}
      resolved -> {:ok, resolved}
    end
  end

  defp to_payload(p) when is_binary(p), do: p
  defp to_payload(p) when is_atom(p), do: Atom.to_string(p)
  defp to_payload(p) when is_number(p), do: to_string(p)
  defp to_payload(p), do: Jason.encode!(p)

  # --- performance ----------------------------------------------------------

  # Every clause returns :performed or {:failed, reason}. They used to return
  # whatever Logger.warning/1 happened to return, which meant the one thing
  # the caller most wanted to know -- did it work -- was the one thing thrown
  # away. A failed publish and a successful one were indistinguishable to
  # anything but a human reading the log.
  @spec do_perform(effect(), Merlin.Effects.Report.source(), keyword()) ::
          :performed | {:failed, term()}

  defp do_perform({:set_group, group, value}, source, _cause) do
    case Merlin.Groups.set(group, value) do
      :ok ->
        :performed

      {:error, reason} ->
        Logger.warning("#{source_label(source)}: set group #{group} failed: #{inspect(reason)}")
        {:failed, reason}
    end
  end

  defp do_perform({:publish, topic, payload, opts}, source, _cause) do
    case Merlin.MQTT.Connection.publish(topic, payload, opts) do
      :ok ->
        :performed

      {:error, reason} ->
        Logger.warning("#{source_label(source)}: publish #{topic} failed: #{inspect(reason)}")
        {:failed, reason}
    end
  end

  defp do_perform({:publish_fact, topic, path, opts}, source, _cause) do
    case Merlin.MQTT.Connection.publish(topic, fact_payload(path), opts) do
      :ok ->
        :performed

      {:error, reason} ->
        Logger.warning("#{source_label(source)}: publish fact #{topic} failed: #{inspect(reason)}")
        {:failed, reason}
    end
  end

  defp do_perform({:set_fact, path, value}, source, cause) do
    # The causal opts are what make the writer's depth guard enforceable. A
    # rule reacting to a change writes at that change's depth + 1, so a cycle
    # between two rules trips the ceiling instead of spinning forever.
    #
    # `source` reaches the fact, so an operator-written fact is distinguishable
    # from a rule-written one for ever afterwards -- which is the difference
    # between "the latch is fired because something happened" and "the latch is
    # fired because somebody set it by hand at 2am".
    case World.put(path, value, Keyword.merge(cause, source: source)) do
      {:dropped, :max_depth} -> {:failed, :max_depth}
      _changed_or_unchanged -> :performed
    end
  end

  # EVERY NOTIFY CLAUSE JOURNALS ITS OWN OUTCOME, including the failures.
  #
  # `merlind.log` is rotated daily by newsyslog with one generation kept, so
  # "did the house alert me eight days ago" had no answer on this box: the
  # warning a failed Discord send writes was deleted long before anyone
  # asked. `Merlin.Notify.Journal` keeps the attempt in the state directory,
  # which nothing prunes. See its moduledoc for what that cost to learn.
  #
  # The journal is written AFTER the attempt and never gates it.
  defp do_perform({:notify, :discord, message}, source, _cause) do
    outcome =
      case Merlin.Notify.Discord.send(message) do
        :ok ->
          :performed

        {:error, reason} ->
          Logger.warning("#{source_label(source)}: discord notify failed: #{inspect(reason)}")
          {:failed, reason}
      end

    Merlin.Notify.Journal.record(:discord, message, outcome)
    outcome
  end

  # A channel that resolves to the log is how an alerting rule ships before it
  # is trusted to wake anyone. Both vehicle rules use it.
  defp do_perform({:notify, :log, message}, source, _cause) do
    Logger.warning("[notify] #{message}#{source_suffix(source)}")
    Merlin.Notify.Journal.record(:log, message, :performed)
    :performed
  end

  # AN UNKNOWN CHANNEL IS JOURNALLED TOO, and it is the most useful row in the
  # file: a rule naming a channel this build does not implement produces no
  # alert at all, and before the journal the only trace was one warning in a
  # log that lasts a day.
  defp do_perform({:notify, channel, message}, source, _cause) do
    Logger.warning(
      "#{source_label(source)}: unknown notify channel #{inspect(channel)}: #{message}"
    )

    outcome = {:failed, {:unknown_channel, channel}}
    Merlin.Notify.Journal.record(channel, message, outcome)
    outcome
  end

  defp do_perform({:log, level, message}, source, _cause) do
    Logger.log(level, "#{message}#{source_suffix(source)}")
    :performed
  end

  # --- attribution ----------------------------------------------------------

  # `rule: :lamps_toggle` becomes `{:rule, :lamps_toggle}` so that everything
  # downstream has one shape to match on, and the rendered suffix is unchanged
  # -- " (lamps_toggle)" is what the soak runbook greps for.
  defp rule_source(nil), do: nil
  defp rule_source(rule), do: {:rule, rule}

  @doc false
  # WHAT A PUBLISHED FACT CARRIES, AND WHY IT IS AGES AND NOT TIMESTAMPS.
  #
  # `changed_at` and `observed_at` are MONOTONIC (see `Merlin.Fact`), chosen so
  # an NTP step cannot make a fact appear to arrive from the future -- and
  # meaningless outside this VM, so something has to cross that boundary.
  # `Merlin.Snapshot` crosses it with per-fact AGES plus one wall stamp, and this
  # does the same, for a reason worth keeping written down:
  #
  # The first version of this published derived absolutes, `as_of` and `since`.
  # They JITTER. Each publication re-derives them by subtracting a monotonic age
  # from a freshly read wall clock, and the two clocks are read at slightly
  # different instants, so two messages about an UNCHANGED fact disagreed about
  # when it last changed -- by 0.4 ms in the test that caught it. A reader
  # diffing `since` to spot an edge would see edges that never happened.
  #
  # Ages do not have that property: while a value holds, `changed_ago_ms` only
  # grows, and a DROP is exactly the edge. So:
  #
  # The value's wire form is Jason's: an atom renders as its own name and a
  # boolean as a boolean, which is what merlin's vocabulary of states wants. An
  # earlier draft stringified atoms by hand here; it was redundant, a mutation
  # control proved it could be removed without changing a single byte, and dead
  # weight that looks load-bearing is worse than none.
  #
  #   value            what the fact says, or "unknown" if it is stale, absent,
  #                    or genuinely unknown -- three cases a reader must not be
  #                    able to tell apart, because none of them is an answer
  #   at               when this MESSAGE was published, wall clock. Load-bearing
  #                    on a RETAINED topic: the broker may replay it hours later
  #                    and without its own stamp there is no telling a fresh
  #                    level from one held since yesterday. Absolute here is
  #                    safe -- it describes the message, not a fact's history,
  #                    so nothing compares it across publications.
  #   observed_ago_ms  how long since the value was last confirmed
  #   changed_ago_ms   how long since it last changed; the edge, for a reader
  #                    that was not listening when it happened
  #
  # Both ages are null when the value is not an answer: a stale fact has no
  # honest "how long since it changed", which is the rule `unchanged_for?`
  # already follows.
  @spec fact_payload(Merlin.Path.t()) :: binary()
  def fact_payload(path) do
    now = System.monotonic_time(:millisecond)

    body =
      case World.fetch(path) do
        {:ok, fact} ->
          if Merlin.Fact.stale?(fact, now) or fact.value == :unknown do
            %{value: "unknown", observed_ago_ms: nil, changed_ago_ms: nil}
          else
            %{
              value: fact.value,
              observed_ago_ms: max(now - fact.observed_at, 0),
              changed_ago_ms: Merlin.Fact.changed_ago(fact, now)
            }
          end

        :error ->
          %{value: "unknown", observed_ago_ms: nil, changed_ago_ms: nil}
      end

    Jason.encode!(Map.put(body, :at, DateTime.to_iso8601(DateTime.utc_now())))
  end

  @spec source_suffix(Merlin.Effects.Report.source()) :: binary()
  def source_suffix(nil), do: ""
  def source_suffix({:rule, rule}), do: " (#{rule})"
  def source_suffix({:operator, who}), do: " (operator #{who})"
  def source_suffix(other), do: " (#{inspect(other)})"

  defp source_label(nil), do: "effect"
  defp source_label({:rule, rule}), do: "rule #{rule}"
  defp source_label({:operator, who}), do: "operator #{who}"
  defp source_label(other), do: inspect(other)
end
