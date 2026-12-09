import { allTicketTitles } from "./oracle.ts";

const TTL_MS = 60_000;
let cache: { at: number; titles: Map<string, string> } | null = null;

/** `text` with ` (title)` after each known ticket id; unknown ids, and ids the writer
 *  already followed with a parenthesis, stay as written. Mirrors TerminalRefLink.titled. */
export function expandTicketIds(text: string, titles: ReadonlyMap<string, string>): string {
  return text.replace(/[A-Za-z0-9][\w.-]*[A-Za-z0-9]/g, (token, offset: number) => {
    const title = titles.get(token);
    if (!title || text.startsWith(" (", offset + token.length)) return token;
    return `${token} (${title.length > 60 ? `${title.slice(0, 59)}…` : title})`;
  });
}

/** Expand ids using a minute-cached read of every board; any failure sends the text as is. */
export async function withTicketTitles(text: string): Promise<string> {
  try {
    if (!cache || Date.now() - cache.at > TTL_MS)
      cache = { at: Date.now(), titles: await allTicketTitles() };
    return expandTicketIds(text, cache.titles);
  } catch {
    return text;
  }
}
