// Telegram approval prompts that outlive a sidecar restart (juancode-ia9j.44). The gate emits
// `resolved` in-process only, so after a restart an old prompt kept its buttons. We keep the
// message refs in the trust DB (assistant.sqlite, a second connection to the same file) and
// read the approval's state and full args from the gate's own table.

import { mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { oracleDir } from "./oracle.ts";

export interface ApprovalRef {
  chatId: number;
  messageId: number;
  text: string;
}

export class ApprovalRefs {
  private db: DatabaseSync;

  constructor(path = join(oracleDir(), "assistant.sqlite")) {
    if (path !== ":memory:") mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    this.db = new DatabaseSync(path);
    this.db.exec(`PRAGMA busy_timeout=5000;
      CREATE TABLE IF NOT EXISTS telegram_approval_refs (
        approval_id TEXT NOT NULL, chat_id INTEGER NOT NULL, message_id INTEGER NOT NULL,
        text TEXT NOT NULL, PRIMARY KEY (approval_id, chat_id)
      );`);
  }

  save(approvalId: string, r: ApprovalRef) {
    this.db
      .prepare("INSERT OR REPLACE INTO telegram_approval_refs VALUES (?,?,?,?)")
      .run(approvalId, r.chatId, r.messageId, r.text);
  }

  /** Every prompt we sent that has not been written over yet. */
  all(): { approvalId: string; ref: ApprovalRef }[] {
    return (
      this.db
        .prepare(
          "SELECT approval_id AS approvalId, chat_id AS chatId, message_id AS messageId, text FROM telegram_approval_refs",
        )
        .all() as unknown as (ApprovalRef & { approvalId: string })[]
    ).map(({ approvalId, ...ref }) => ({ approvalId, ref }));
  }

  remove(approvalId: string) {
    this.db.prepare("DELETE FROM telegram_approval_refs WHERE approval_id=?").run(approvalId);
  }

  /** The gate's row for an approval: state plus the exact args (`undefined` = pruned). */
  approval(id: string): { state: string; tool: string; args: string } | undefined {
    try {
      return this.db.prepare("SELECT state, tool, args FROM trust_approvals WHERE id=?").get(id) as
        | { state: string; tool: string; args: string }
        | undefined;
    } catch {
      return undefined; // the gate has never created its table
    }
  }

  close() {
    this.db.close();
  }
}

let shared: ApprovalRefs | undefined;
export const approvalRefs = () => (shared ??= new ApprovalRefs());
