import { viewLabel } from "../entities/views.js";
import { day } from "./html.js";

/** Field names that read better under another name on screen. */
const OVERRIDES: Readonly<Record<string, string>> = Object.freeze({
  next_date: "Follow up on",
});

/** A field name as a person reads it: "next_step" -> "Next step", "next_date" -> "Follow up on". */
export function fieldLabel(name: string): string {
  return OVERRIDES[name] ?? viewLabel(name);
}

/** A field value as shown in a list cell: dates as plain days, the rest as they are (the caller escapes). */
export function cellText(kind: string | undefined, value: unknown, timeZone?: string): string {
  if (value === null || value === undefined) return "";
  return kind === "date" ? day(value, timeZone) : String(value);
}
