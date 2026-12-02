// Compatibility adapter for the isolated pilot; all evidence comes from the shared reader.
import { bindBeadsBrief } from "./beads-brief.ts";

export async function bindNodBoard(env: NodeJS.ProcessEnv) {
  const reader = await bindBeadsBrief(
    { project: env.JUANCODE_NOD_PROJECT ?? "", store: env.JUANCODE_NOD_STORE ?? "" },
    env,
  );
  return reader.board;
}
