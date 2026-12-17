// Mirror of the Swift-owned docs/desktop-control-protocol.md, version 1.
import { z } from "zod";

export const REQUEST_LIMIT = 1_048_576;
export const RESPONSE_LIMIT = 8_388_608;
export const opaqueID = z
  .string()
  .min(1)
  .refine(
    (value) =>
      Buffer.byteLength(value) <= 256 &&
      ![...value].some((char) => char.codePointAt(0)! < 32 || char.codePointAt(0) === 127),
  );
export const observeInput = z.object({ includeScreenshot: z.boolean().optional() }).strict();
export const pressInput = z.object({ target: opaqueID }).strict();
export const requestSchema = z.discriminatedUnion("op", [
  observeInput.extend({ v: z.literal(1), id: opaqueID, op: z.literal("observe") }),
  pressInput.extend({ v: z.literal(1), id: opaqueID, op: z.literal("press") }),
  z.object({ v: z.literal(1), id: opaqueID, op: z.literal("cancel"), cancelId: opaqueID }).strict(),
]);
export const errorCode = z.enum([
  "denied",
  "ungranted",
  "wrong_session",
  "revoked",
  "stale_target",
  "unavailable",
  "cancelled",
  "invalid_request",
]);
const observation = z
  .object({
    id: opaqueID,
    targets: z.array(z.object({ target: opaqueID, role: z.string(), label: z.string() }).strict()),
    truncated: z.boolean(),
  })
  .strict();
const png = z.string().refine((value) => {
  if (!/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/u.test(value))
    return false;
  const bytes = Buffer.from(value, "base64");
  return bytes.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]));
});
export const responseSchema = z.discriminatedUnion("ok", [
  z
    .object({
      v: z.literal(1),
      id: opaqueID,
      ok: z.literal(true),
      observation: observation.optional(),
      image: z
        .object({ mimeType: z.literal("image/png"), base64: png })
        .strict()
        .optional(),
    })
    .strict(),
  z
    .object({
      v: z.literal(1),
      id: opaqueID,
      ok: z.literal(false),
      error: z.object({ code: errorCode, message: z.string() }).strict(),
    })
    .strict(),
]);
export type DesktopResponse = z.infer<typeof responseSchema>;
export type DesktopInput =
  | { op: "observe"; includeScreenshot?: boolean }
  | { op: "press"; target: string };
export class DesktopError extends Error {
  constructor(public readonly code: z.infer<typeof errorCode>) {
    super(code);
  }
}
