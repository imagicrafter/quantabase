import type { LayoutRpc } from "../entities/layout-service.js";
import { appRpc } from "./store.js";

/** The Layouts screen's calls to the database, as one signed-in person (migration 0106). */
export const appLayoutRpc = (email: string): LayoutRpc => (call, a) => {
  switch (call) {
    case "get": return appRpc("app_layout_get", { p_email: email });
    case "usage": return appRpc("engine_layout_usage", {});
    case "version": return appRpc("app_layout_version_get", { p_email: email, p_version: a["version"] });
    case "apply":
      return appRpc("app_layout_apply", { p_email: email, p_layout: a["layout"], p_house_style: a["house_style"], p_expected_version: a["expected_version"], p_note: a["note"] });
    case "restore": return appRpc("app_layout_restore", { p_email: email, p_version: a["version"], p_expected_version: a["expected_version"] });
  }
};
