import assert from "node:assert/strict";
import { test } from "node:test";
import fs from "node:fs";
import path from "node:path";
import { json, listen, startRelay, until } from "./support/every-call.mjs";

// A meeting written up: the main point first, tasks with whose they are, and every line with where in the
// transcript it is from. The model is a stand-in and the meeting is made up.

const at = (minute) => `2026-03-11T10:${String(minute).padStart(2, "0")}:00.000Z`;
const said = [
  { seq: 0, at: at(0), text: "The old pump is leaking again.", speaker: "Priya" },
  { seq: 1, at: at(1), text: "Then we buy the new one, for 1,240 euros." },
  { seq: 2, at: at(2), text: "Agreed. I'll book the crane by Thursday.", speaker: "Priya" },
  { seq: 3, at: at(8), text: "And somebody has to pay the invoice." },
];
const answer = {
  title: "Pump and crane", point: [{ text: "The new pump is bought for 1,240 euros.", lines: [2, 3] }],
  summary: [{ text: "The old pump leaks again.", lines: [1] }, { text: "The mayor resigned.", lines: [] }, { text: "It rained all day.", lines: [99] }],
  decisions: [{ text: "Buy the new pump.", lines: [2, 3] }],
  tasks: [
    { who: "Priya", task: "Book the crane", due: "by Thursday", when: "2026-03-12T09:00", lines: [3] },
    { who: "Marcus", task: "Pay the invoice", due: "", when: "", lines: [4] },
  ],
  questions: [],
};
const settings = { ai: { provider: "compatible", baseUrl: "http://127.0.0.1:1/v1", models: { smart: "made-up" } } };

// A relay whose model writes up with `writes()`, and has no to-dos to give.
async function bench(writes) {
  const asked = [];
  const model = await listen((_request, body, response) => {
    const sent = JSON.parse(body);
    const system = sent.messages[0].content;
    const writeUp = system.includes("You write up meetings");
    if (writeUp) asked.push(sent);
    const text = writeUp ? writes() : /list what the wearer/.test(system) ? '{"todos": []}' : "NONE";
    if (!sent.stream) return json(response, 200, { choices: [{ message: { content: text }, finish_reason: "stop" }], usage: {} });
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(`data: ${JSON.stringify({ choices: [{ delta: { content: text }, finish_reason: null }] })}\n\ndata: ${JSON.stringify({ choices: [{ delta: {}, finish_reason: "stop" }] })}\n\ndata: [DONE]\n\n`);
  });
  const config = structuredClone(settings);
  config.ai.baseUrl = `http://127.0.0.1:${model.address().port}/v1`;
  const relay = await startRelay({ config });
  const keep = (record) => {
    const whole = { title: "Meeting", ended: null, notes: [], summary: "", ...record };
    fs.writeFileSync(path.join(relay.data, "meetings", record.id + ".json"), JSON.stringify(whole));
    return record.id;
  };
  return { asked, relay, keep, stop: async () => { await relay.stop(); model.close(); } };
}

test("a meeting is written up with its main point first, whose each task is, and where every line is from", async () => {
  const { asked, relay, keep, stop } = await bench(() => JSON.stringify(answer));
  try {
    // What the relay seeds of its own is written up too: only this meeting is looked at.
    const id = keep({ id: "20260311-100000-pump", started: at(0), segments: said });
    const { status, body } = await relay.send("POST", `/api/meetings/${id}/finish`);
    assert.equal(status, 200, JSON.stringify(body));
    const sent = asked.find((one) => one.messages[1].content.includes("leaking"));
    assert.match(sent.messages[1].content, /^The meeting started 2026-03-11T10:00:00\+00:00 \(Wed\)\.\n\nTranscript:\n\[1\] Priya: The old pump is leaking again\.\n\[2\] Then we buy/);
    assert.equal(body.title, "Pump and crane");
    const { writeUp } = body;
    assert.deepEqual(writeUp.point, [{ text: "The new pump is bought for 1,240 euros.", spans: [[at(1), at(2)]] }]);
    // What named no line, or one that is not there, is gone.
    assert.deepEqual(writeUp.summary, [{ text: "The old pump leaks again.", spans: [[at(0), at(0)]] }]);
    // Nobody in the meeting is called Marcus.
    assert.deepEqual(writeUp.tasks, [
      { who: "Priya", task: "Book the crane", due: "by Thursday", when: "2026-03-12T09:00", spans: [[at(2), at(2)]] },
      { who: "someone", task: "Pay the invoice", due: "", when: "", spans: [[at(8), at(8)]] },
    ]);
    // For a reader that knows nothing of that, the text it always had, with its headings.
    assert.match(body.summary, /^Pump and crane\n\n## Main point\nThe new pump/);
    for (const heading of ["Summary", "Decisions", "Action items", "Open questions"]) assert.match(body.summary, new RegExp(`^## ${heading}$`, "m"));
    assert.ok(!/Marcus|mayor|rained/.test(JSON.stringify(body)));
    assert.deepEqual((await relay.get("/api/meetings/" + id)).body, body);

    const recent = (await relay.get("/api/recent")).body.meetings.find((one) => one.id === id);
    assert.equal(recent.summary, "The new pump is bought for 1,240 euros. The old pump leaks again.");
    assert.equal(recent.actions, "Priya: Book the crane (by Thursday). Someone: Pay the invoice");
  } finally {
    await stop();
  }
});

test("a meeting written up before this keeps its text, and the glasses still get it", async () => {
  const { relay, keep, stop } = await bench(() => JSON.stringify(answer));
  try {
    const id = keep({ id: "20260312-090000-olds", title: "Old one", started: "2026-03-12T09:00:00.000Z", ended: "2026-03-12T09:30:00.000Z", segments: said,
      summary: "Old one\n\n## Summary\nIt was planned.\n\n## Decisions\nNone recorded.\n\n## Action items\n- Sam: call" });
    const whole = (await relay.get("/api/meetings/" + id)).body;
    assert.equal(whole.writeUp, undefined);
    const recent = (await relay.get("/api/recent")).body.meetings.find((one) => one.id === id);
    assert.deepEqual([recent.summary, recent.actions], ["It was planned.", "- Sam: call"]);
  } finally {
    await stop();
  }
});

test("a meeting recorded on purpose is never skipped, and one that cannot be read says so and keeps its words", async () => {
  let writes = JSON.stringify({ ...answer, title: "SKIP", point: [], summary: [], decisions: [], tasks: [] });
  const { asked, relay, keep, stop } = await bench(() => writes);
  try {
    const id = keep({ id: "20260311-110000-skip", started: at(0), segments: said });
    const { status, body } = await relay.send("POST", `/api/meetings/${id}/finish`);
    assert.equal(status, 200);
    assert.match(body.summary, /Nothing in the transcript could be written up/);
    assert.deepEqual(body.writeUp.tasks, []);

    writes = "I would rather not.";
    const other = keep({ id: "20260311-120000-read", started: at(0), segments: said });
    const before = asked.length;
    const failed = await relay.send("POST", `/api/meetings/${other}/finish`);
    assert.equal(failed.status, 502);
    assert.match(failed.body.error, /could not write that up/);
    assert.equal(asked.length - before, 2, "asked once more, and no further");
    const kept = (await relay.get("/api/meetings/" + other)).body;
    assert.deepEqual([kept.segments.length, kept.summary], [4, ""]);
  } finally {
    await stop();
  }
});

test("an overheard stretch the model calls no meeting is passed over", async () => {
  const { relay, stop } = await bench(() => JSON.stringify({ title: "SKIP", point: [], summary: [], decisions: [], tasks: [], questions: [] }));
  try {
    await until(() => /skipped \d+ pieces/.test(relay.output), "the stretch to be passed over");
    assert.deepEqual((await relay.get("/api/meetings")).body.meetings.filter((one) => one.hasSummary), []);
  } finally {
    await stop();
  }
});
