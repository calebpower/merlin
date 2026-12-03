defmodule Merlin.Notify.Journal do
  @moduledoc """
  A durable record of every notification this daemon tried to send.

  # Why it exists

  `merlind.log` is rotated by `newsyslog` daily, keeping one compressed
  generation. So the question "did the house alert me on the 24th" was
  unanswerable on the 3rd: the log that would have said so was deleted eight
  days earlier, and the only surviving evidence was a persisted machine state
  that said a latch had fired at some point and nothing about whether the
  message left the building.

  That was measured the hard way. Reconstructing one alert cost a reading of
  zigbee2mqtt's logs, a persisted rule state, a fact's `changed_at`, and the
  operator's own memory of a phone notification -- and three of my four
  intermediate conclusions were wrong, because every source had been rotated
  or truncated somewhere I did not look. A SAFETY ALERT WITH NO DURABLE RECORD
  IS AN ALERT NOBODY CAN AUDIT.

  # It records the FAILURES, which is the half that was invisible

  A Discord send that fails writes one `Logger.warning` and is gone with the
  next rotation. Nothing else anywhere says a notification was attempted and
  lost. Those are exactly the events worth keeping: a successful alert already
  announced itself to a human, and a failed one announced itself to nobody.

  # It lives in the state directory, not /var/log

  `newsyslog` owns `/var/log` and will rotate anything it is told to. The
  state directory is merlin's own, already backed up with the fact snapshot
  and the key database, and nothing else prunes it.

  NOT ROTATED, deliberately. Notifications are rare -- this house produced
  none at all across ten days of retained logs -- so the file grows by
  nothing in normal operation. If it ever grows fast, that is a rule firing
  in a loop, which is a thing the operator must SEE rather than have quietly
  rotated away underneath them.

  # A journal failure never costs the notification

  Writing is best-effort: if the file cannot be appended to, that is logged
  and the notification still goes. The journal exists to explain what merlin
  did, and a record-keeper that can veto the thing it records is worse than
  no record-keeper.
  """

  require Logger

  @doc "The journal's path. `MERLIN_NOTIFY_JOURNAL` overrides it for a test."
  @spec path() :: binary()
  def path do
    System.get_env("MERLIN_NOTIFY_JOURNAL") ||
      Path.join(Merlin.Config.state_dir(), "notify.log")
  end

  @doc """
  Append one attempt: the channel, what was sent, and how it went.

  `outcome` is `:performed` or `{:failed, reason}`, the same values
  `Merlin.Effects.do_perform/3` returns, so a caller cannot describe the
  result differently from the way it reports it.

  ONE LINE PER ATTEMPT, tab separated, with newlines in the message escaped.
  A record a reader has to parse across lines is a record whose boundaries
  move when somebody edits a rule's prose.
  """
  @spec record(atom(), binary(), :performed | {:failed, term()}) :: :ok
  def record(channel, message, outcome) do
    line =
      [
        DateTime.utc_now() |> DateTime.to_iso8601(),
        to_string(channel),
        describe(outcome),
        one_line(message)
      ]
      |> Enum.join("\t")

    case File.open(path(), [:append, :utf8], &IO.puts(&1, line)) do
      {:ok, :ok} ->
        :ok

      {:error, reason} ->
        # The notification is NOT failed by this. See the moduledoc: the
        # journal explains what merlin did and must never decide it.
        Logger.warning("notify journal unwritable at #{path()}: #{inspect(reason)}")
        :ok
    end
  end

  defp describe(:performed), do: "performed"
  defp describe({:failed, reason}), do: "failed " <> inspect(reason)
  defp describe(other), do: inspect(other)

  # Tabs too, not only newlines: the separator cannot appear inside a field or
  # a reader splitting on it sees a column that is not there.
  defp one_line(message) do
    message
    |> to_string()
    |> String.replace(["\r\n", "\n", "\r"], "\\n")
    |> String.replace("\t", "\\t")
  end
end
