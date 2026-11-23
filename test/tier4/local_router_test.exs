defmodule Merlin.HTTP.LocalRouterTest do
  @moduledoc """
  Tier 4: server contract, loopback side.

  `Merlin.HTTP.LocalRouter`'s own moduledoc calls `/facts.json` "the debugging
  tool for the cutover: it is how you check what the daemon actually believes,
  rather than inferring it from behaviour". It had no tests at all, and the
  consequence was not hypothetical: the endpoint reported one age, `age_ms`,
  which is time since the value was last CONFIRMED, and a reader asking it
  "when did this last change" got a small, plausible, wrong number every time.

  What this tier answers that a unit test on `Merlin.Fact` cannot: that the
  accessor is actually WIRED to the field a reader sees. A correct accessor
  reached through a mistyped key is indistinguishable from a missing feature,
  and the unit test passes either way.
  """

  use ExUnit.Case, async: false

  import Plug.Test

  @moduletag :tier4

  alias Merlin.{Fact, World}

  @router Merlin.HTTP.LocalRouter
  @opts Merlin.HTTP.LocalRouter.init([])

  defp path(suffix), do: [:test, "lr#{System.unique_integer([:positive])}", suffix]

  defp get_facts(prefix) do
    conn = conn(:get, "/facts.json?prefix=#{prefix}") |> @router.call(@opts)
    assert conn.status == 200
    Jason.decode!(conn.resp_body)
  end

  describe "/facts.json reports BOTH ages" do
    test "a re-observed unchanged value has a small age_ms and a large changed_ago_ms" do
      # THE WHOLE POINT OF THE FIELD. A door sensor heartbeating an unchanged
      # `contact` resets observed_at every few minutes, so age_ms on a door is
      # always near zero no matter when the door actually moved. Only
      # changed_ago_ms carries the edge.
      p = path(:contact)
      World.put(p, true)
      Process.sleep(25)
      assert :unchanged = World.put(p, true)

      doc = get_facts(Enum.join(Enum.map(p, &to_string/1), "."))
      assert doc["count"] == 1
      [f] = doc["facts"]

      assert Map.has_key?(f, "age_ms"), "age_ms missing"
      assert Map.has_key?(f, "changed_ago_ms"), "changed_ago_ms missing from /facts.json"

      assert f["changed_ago_ms"] >= 25,
             "the value last changed >=25ms ago, got #{f["changed_ago_ms"]}"

      assert f["changed_ago_ms"] > f["age_ms"],
             "changed_ago_ms (#{f["changed_ago_ms"]}) must exceed age_ms " <>
               "(#{f["age_ms"]}) for a value that was re-observed after it changed"
    end

    test "a fact that has only ever been written once reports the two ages as near-equal" do
      # The guard against the opposite error: changed_ago_ms must not be some
      # constant or a copy of a different clock. With no re-observation the
      # two ages describe the same instant and must agree closely.
      p = path(:power)
      World.put(p, :on)

      [f] = get_facts(Enum.join(Enum.map(p, &to_string/1), "."))["facts"]

      assert abs(f["changed_ago_ms"] - f["age_ms"]) <= 5,
             "one write, so both ages describe the same instant: " <>
               "age_ms=#{f["age_ms"]} changed_ago_ms=#{f["changed_ago_ms"]}"
    end

    test "both ages are reported for a STALE fact, unlike the MQTT payload" do
      # Merlin.Effects nils both ages for a stale fact so that a reader cannot
      # tell a stale fact from an unknown one. This endpoint deliberately does
      # the opposite: it exists to say what the daemon believes, so it reports
      # the ages and flags the staleness separately.
      p = path(:power)
      World.put(p, :on, stale_after: 1)
      Process.sleep(25)

      [f] = get_facts(Enum.join(Enum.map(p, &to_string/1), "."))["facts"]

      assert f["stale"] == true, "expected the fact to have aged past stale_after"
      assert is_integer(f["age_ms"]), "age_ms withheld for a stale fact"
      assert is_integer(f["changed_ago_ms"]), "changed_ago_ms withheld for a stale fact"
    end
  end

  describe "the endpoint agrees with the accessors it is built from" do
    test "the reported ages match Fact.age/2 and Fact.changed_ago/2" do
      p = path(:contact)
      World.put(p, true)
      Process.sleep(10)
      World.put(p, true)

      {:ok, fact} = World.fetch(p)
      [f] = get_facts(Enum.join(Enum.map(p, &to_string/1), "."))["facts"]

      # EXACT ALGEBRA, NOT A CLOCK COMPARISON. An earlier draft of this arm
      # asserted the endpoint's ages against `Fact.age/2` called from the
      # test, and it failed: the two are read at different instants, so the
      # difference is whatever the scheduler did in between (7 ms, the run
      # that caught it). That is not a property of this change, and no
      # tolerance makes it one -- widening it would only hide a real
      # regression behind a number chosen to pass.
      #
      # The invariant that IS exact: the endpoint computes both ages from one
      # `now`, so their difference cancels it and leaves the fixed interval
      # between the change and the last observation.
      assert f["changed_ago_ms"] - f["age_ms"] ==
               fact.observed_at - fact.changed_at,
             "the two ages must differ by exactly observed_at - changed_at"

      # And that the accessors are the ones being reported, to within the
      # direction of time: the endpoint read its clock BEFORE we read ours.
      assert f["age_ms"] <= Fact.age(fact)
      assert f["changed_ago_ms"] <= Fact.changed_ago(fact)
      assert f["age_ms"] >= 0
    end
  end
end
