/** The names people see for the kinds of person: one map, used by People, Who sees what and the menu. */
export const ROLE_NAMES: Readonly<Record<string, string>> = { reader: "Member", viewer: "Viewer", administrator: "Administrator", reviewer: "Member" };

export const roleName = (role: unknown): string => ROLE_NAMES[String(role)] ?? String(role);
