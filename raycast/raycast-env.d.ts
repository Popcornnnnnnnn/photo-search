/// <reference types="@raycast/api">

/* 🚧 🚧 🚧
 * This file is auto-generated from the extension's manifest.
 * Do not modify manually. Instead, update the `package.json` file.
 * 🚧 🚧 🚧 */

/* eslint-disable @typescript-eslint/ban-types */

type ExtensionPreferences = {
  /** Search Mode - Hybrid shows instant text/OCR hits first and reranks with local visual AI via the headless Photo Search bridge. */
  "searchMode": "hybrid" | "lexical",
  /** Default Photo Action - Primary action triggered by Return (↵) on a photo in Raycast. */
  "defaultPhotoAction": "openInApplePhotos" | "openInPhotoSearch" | "inspect" | "copyImage" | "quickLook",
  /** Auto-Start Background Search Bridge - Start a headless background search bridge for hybrid visual search without launching Photo Search.app. */
  "autoStartCompanion": boolean,
  /** Photo Search App Path - Path to the installed Photo Search companion app bundle. */
  "appPath": string,
  /** Results Limit - Maximum number of results to display per query. */
  "resultLimit": "20" | "40" | "60" | "100"
}

/** Preferences accessible in all the extension's commands */
declare type Preferences = ExtensionPreferences

declare namespace Preferences {
  /** Preferences accessible in the `search-photos` command */
  export type SearchPhotos = ExtensionPreferences & {}
  /** Preferences accessible in the `search-videos` command */
  export type SearchVideos = ExtensionPreferences & {}
  /** Preferences accessible in the `visual-search-status` command */
  export type VisualSearchStatus = ExtensionPreferences & {}
}

declare namespace Arguments {
  /** Arguments passed to the `search-photos` command */
  export type SearchPhotos = {}
  /** Arguments passed to the `search-videos` command */
  export type SearchVideos = {}
  /** Arguments passed to the `visual-search-status` command */
  export type VisualSearchStatus = {}
}

