// From dashboard/spa: node --test tests/flow-model.test.mjs (Node 22.18+).
import assert from "node:assert/strict"
import test from "node:test"
import { modelRouteCard, routerCard, routerPulses } from "../src/lib/flow-model.ts"

function model(id, name, rates) {
  return {
    model_id: id,
    name,
    enabled: true,
    rate: rates.includes(null) ? null : rates.reduce((sum, rate) => sum + rate, 0),
    bindings: rates.map((rate, i) => ({
      model_id: String(id),
      provider_id: String(i + 1),
      provider: `provider-${i + 1}`,
      upstream: "shared",
      enabled: true,
      weight: 1,
      priority: i,
      rate,
      source: "events",
      attempts_1m: null,
      failures_1m: null,
      cooling: false,
      degraded: false,
    })),
  }
}

test("every model and binding is visible, with a shared traffic scale", () => {
  const busy = model(1, "busy", [0, 8, 2, 1, 0, 4])
  const warm = model(2, "warm", [4])
  warm.bindings[0].rate = 0
  warm.bindings[0].attempts_1m = 4
  const idle = Array.from({ length: 5 }, (_, i) => model(i + 3, `idle-${i}`, [0]))
  idle[0].enabled = false

  const graph = modelRouteCard([...idle, warm, busy])
  assert.deepEqual(graph.groups.map((g) => g.name), ["busy", "warm", ...idle.map((m) => m.name)])
  assert.deepEqual(graph.groups[0].targets.map((t) => t.rate), [8, 4, 2, 1, 0, 0])
  assert.equal(graph.groups[1].targets[0].bar, 0.5)
  assert.equal(graph.groups[2].enabled, false)
  const branches = graph.links.filter((link) => link.from === "hub")
  assert.deepEqual(
    branches.map(({ to, rate }) => [to, rate]),
    graph.groups.map(({ key, rate }) => [key, rate]),
  )
  assert.equal(graph.links.length, graph.groups.length + 12)
  assert.equal(new Set(graph.links.map((link) => link.to)).size, graph.links.length)
  assert.equal(graph.targetTotal, 19)
  for (const group of graph.groups) {
    assert.deepEqual(
      graph.links.filter((link) => link.from === group.key).map((link) => link.to),
      group.targets.map((target) => target.key),
    )
  }
})

test("an empty catalog hides the graph; missing rates stay unknown", () => {
  assert.equal(modelRouteCard([]), null)
  const graph = modelRouteCard([model(1, "partial", [4, null])])
  assert.equal(graph.targetTotal, null)
  assert.equal(graph.links.find((link) => link.from === "hub").rate, null)
  assert.equal(graph.groups[0].targets[1].rateText, "—")
})

test("auto graph points into the Auto router box before serving bindings", () => {
  const a = model(1, "a", [4, 1])
  const b = model(2, "b", [2])
  const graph = routerCard(
    {
      model: "janus-auto",
      enabled: true,
      routable: true,
      members: [
        { ...a, tier: "fast" },
        { ...b, tier: "big" },
      ],
      tiers: { fast: ["a"], big: ["b"] },
      refused_rates: {},
      zone_rates: {},
    },
    { ringOn: true },
  )
  assert.equal(graph.hub.label, "janus-auto")
  assert.equal(graph.router.key, "router")
  assert.equal(graph.router.label, "Auto router")
  assert.equal(graph.router.rate, 7)
  const inbound = graph.links.find((link) => link.to === "router")
  assert.deepEqual(inbound, { from: "hub", to: "router", rate: 7, tone: "ok" })
  const serving = graph.links.filter((link) => link.from === "router")
  assert.equal(serving.length, graph.targets.length)
  assert.ok(serving.every((link) => link.requested === "janus-auto"))
  const incoming = new Map(graph.links.map((link) => [link.to, link]))
  for (const target of graph.targets) {
    assert.equal(incoming.get(target.key).from, "router")
    assert.equal(incoming.get("router").from, "hub")
  }
})

test("direct and auto picks sharing an upstream travel only their own links", () => {
  const a = model(1, "a", [4])
  const b = model(2, "b", [2])
  const graph = modelRouteCard([a, b])
  const router = routerCard(
    {
      model: "auto",
      enabled: true,
      routable: true,
      members: [{ ...a, tier: "fast" }],
      tiers: { fast: ["a"] },
      refused_rates: {},
      zone_rates: {},
    },
    { ringOn: true },
  )
  const pick = (idx, requested, route) => ({ ...route.bindings[0], boot_id: "boot", idx, requested })
  const events = [pick(1, "a", a), pick(2, "auto", a), pick(3, "b", b), pick(4, "a", b)]
  const direct = routerPulses(graph.links, events, 2000)
  assert.deepEqual(direct.map((p) => p.id), ["boot:1", "boot:3"])
  assert.deepEqual(direct.map((p) => p.target), graph.groups.map((g) => g.targets[0].key))
  assert.notEqual(direct[0].target, direct[1].target)
  const incoming = new Map(graph.links.map((link) => [link.to, link]))
  for (const pulse of direct) {
    const binding = incoming.get(pulse.target)
    assert.equal(incoming.get(binding.from).from, "hub")
  }
  const auto = routerPulses(router.links, events, 2000)
  assert.deepEqual(auto.map((p) => p.id), ["boot:2"])
  const autoIncoming = new Map(router.links.map((link) => [link.to, link]))
  const binding = autoIncoming.get(auto[0].target)
  assert.equal(binding.from, "router")
  assert.equal(autoIncoming.get(binding.from).from, "hub")
})
