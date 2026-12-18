import { viewLabel } from "../entities/views.js";
import { day } from "./html.js";

type Labelled = { readonly name: string; readonly label?: string };

/**
 * A field name as a person reads it: the template's own `label` when the shelf
 * has one for it ("next_date" -> "Follow up on"), else the name in plain words
 * ("next_step" -> "Next step").
 */
export function fieldLabel(name: string, fields: readonly Labelled[] = []): string {
  return fields.find((f) => f.name === name)?.label ?? viewLabel(name);
}

/** A field value as shown in a list cell: dates as plain days, the rest as they are (the caller escapes). */
export function cellText(kind: string | undefined, value: unknown, timeZone?: string): string {
  if (value === null || value === undefined) return "";
  return kind === "date" ? day(value, timeZone) : String(value);
}
