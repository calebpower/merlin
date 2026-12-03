defmodule Merlin.Notify.JournalTest do
  @moduledoc """
  Tier 1: the durable record of notification attempts.

  The question this tier answers that no cheaper one can: does an attempt to
  alert a human survive long enough to be audited. It did not before. On this
  house, "did merlin alert me on the 24th" was unanswerable on the 3rd,
  because `newsyslog` rotates `merlind.log` daily keeping one generation and
  the only other evidence was a persisted latch state that says a rule fired
  at some point and nothing about whether the message left the building.

  THE ARM THAT MATTERS IS THE FAILURE ONE. A successful alert already told a
  human; a failed one told nobody, wrote one warning, and vanished with the
  next rotation. Those are the rows the file exists for.
  """

  use ExUnit.Case, async: true

  @moduletag :tier1

  alias Merlin.Notify.Journal

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "merlin-notify-#{System.unique_integer([:positive])}.log"
      )

    System.put_env("MERLIN_NOTIFY_JOURNAL", path)
    on_exit(fn ->
      System.delete_env("MERLIN_NOTIFY_JOURNAL")
      File.rm(path)
    end)

    {:ok, path: path}
  end

  defp rows(path), do: path |> File.read!() |> String.split("\n", trim: true)

  test "a performed notification is recorded with its channel and message", %{path: p} do
    assert :ok = Journal.record(:discord, "a door moved", :performed)

    [row] = rows(p)
    assert [stamp, "discord", "performed", "a door moved"] = String.split(row, "\t")
    # A record whose time cannot be read is not a record.
    assert {:ok, _, _} = DateTime.from_iso8601(stamp)
  end

  test "A FAILED NOTIFICATION IS RECORDED WITH ITS REASON", %{path: p} do
    # THE WHOLE POINT. Before this file a failed send left one Logger.warning
    # in a log with a one-day retention, so an alert that never reached anyone
    # was indistinguishable afterwards from an alert that was never due.
    assert :ok = Journal.record(:discord, "water at the sink", {:failed, :timeout})

    [row] = rows(p)
    assert ["" <> _, "discord", "failed :timeout", "water at the sink"] = String.split(row, "\t")
  end

  test "an unknown channel is recorded, because it alerts nobody at all", %{path: p} do
    assert :ok = Journal.record(:pushover, "a door moved", {:failed, {:unknown_channel, :pushover}})

    [row] = rows(p)
    assert row =~ "pushover"
    assert row =~ "unknown_channel"
  end

  test "records APPEND; a second attempt does not erase the first", %{path: p} do
    Journal.record(:discord, "first", :performed)
    Journal.record(:log, "second", {:failed, :nope})

    assert [a, b] = rows(p)
    assert a =~ "first"
    assert b =~ "second"
  end

  test "a multi-line message becomes ONE line, separators escaped", %{path: p} do
    # A record a reader parses across lines has boundaries that move when
    # somebody edits a rule's prose. Tabs matter as much as newlines: the
    # separator must not appear inside a field.
    Journal.record(:discord, "line one\nline two\r\nthree\twith a tab", :performed)

    assert [row] = rows(p)
    assert row =~ "line one\\nline two\\nthree\\twith a tab"
    refute row =~ ~r/\n./
  end

  test "AN UNWRITABLE JOURNAL DOES NOT FAIL THE NOTIFICATION" do
    # A record-keeper that can veto the thing it records is worse than none.
    # Point it at a path that cannot exist and require :ok anyway.
    System.put_env("MERLIN_NOTIFY_JOURNAL", "/nonexistent-dir-#{System.unique_integer()}/x.log")

    assert :ok = Journal.record(:discord, "the alert still goes", :performed)
  end

  describe "the dispatch actually calls it" do
    test "a notify effect performed through Merlin.Effects lands in the journal", %{path: p} do
      # THE WIRING, NOT THE WRITER. A correct journal reached through no
      # caller is a missing feature that every unit test above still passes.
      # :log rather than :discord so the arm needs no network and no secret.
      ExUnit.CaptureLog.capture_log(fn ->
        Merlin.Effects.perform([{:notify, :log, "driven through the dispatch"}])
      end)

      assert [row] = rows(p)
      assert ["" <> _, "log", "performed", "driven through the dispatch"] =
               String.split(row, "\t")
    end
  end
end
