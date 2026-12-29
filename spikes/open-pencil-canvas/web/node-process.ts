// unifont (inside core) reads `env` from node:process as it loads; OpenPencil's app stubs it alike.
export const env: Record<string, string | undefined> = {};
export default { env };
