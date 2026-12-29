// A pretend agent: builds a card with one design tool call at a time, as design_call would.
const url = `http://127.0.0.1:${process.env.PORT ?? 4391}/api/call`;
const call = async (tool, args) => {
  const r = await (
    await fetch(url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ tool, args, sessionId: "Demo agent" }),
    })
  ).json();
  if (r?.error) throw new Error(`${tool}: ${r.error}`);
  await new Promise((r) => setTimeout(r, 700));
  return r;
};
const card = await call("render", {
  jsx: '<Frame name="Agent card" x={0} y={-420} w={420} h={320} bg="#20243a" rounded={20} flex="col" p={24} gap={12}></Frame>',
});
const add = (jsx) => call("render", { jsx, parent_id: card.id });
const title = await add('<Text size={26} weight="bold" color="#ffffff">Weekly report</Text>');
await add('<Text size={15} color="#9aa4c7">Three sessions finished, one needs you</Text>');
for (const [name, color] of [
  ["Fix login redirect", "#3ecf8e"],
  ["Rename the export button", "#3ecf8e"],
  ["Pick a date format", "#ffb020"],
])
  await add(
    `<Frame name="${name}" w="fill" h={40} bg="#2b3050" rounded={10} flex="row" items="center" px={12} gap={10}><Rectangle w={10} h={10} bg="${color}" rounded={5} /><Text size={14} color="#e6e9f5">${name}</Text></Frame>`,
  );
await call("update_node", { id: title.id, text: "This week's report" });
console.log("done; ⌘Z in the canvas undoes only what you did");
