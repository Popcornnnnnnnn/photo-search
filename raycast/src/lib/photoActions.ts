import type { DefaultPhotoAction } from "./types";

export const DEFAULT_PHOTO_ACTION: DefaultPhotoAction = "openInApplePhotos";

export const PHOTO_ACTION_ORDER: readonly DefaultPhotoAction[] = [
  "openInApplePhotos",
  "openInPhotoSearch",
  "copyImage",
  "inspect",
  "quickLook",
];

export interface PhotoActionAvailability {
  canOpenInPhotos: boolean;
  hasPreview: boolean;
  includeInspect?: boolean;
  includeQuickLook?: boolean;
}

/**
 * Resolves a preference value to a supported default photo action, falling back
 * to `"openInApplePhotos"` when unset or unrecognized.
 */
export function resolveDefaultPhotoAction(value?: string): DefaultPhotoAction {
  if (value && (PHOTO_ACTION_ORDER as readonly string[]).includes(value)) {
    return value as DefaultPhotoAction;
  }
  return DEFAULT_PHOTO_ACTION;
}

/**
 * Orders available photo actions with `preferred` first (when available),
 * falling back to the canonical order when `preferred` is unavailable.
 */
export function orderPhotoActions(
  preferred: DefaultPhotoAction,
  availability: PhotoActionAvailability,
): DefaultPhotoAction[] {
  const available = PHOTO_ACTION_ORDER.filter((action) => {
    switch (action) {
      case "openInApplePhotos":
        return availability.canOpenInPhotos;
      case "openInPhotoSearch":
        return true;
      case "copyImage":
        return true;
      case "inspect":
        return availability.includeInspect !== false;
      case "quickLook":
        return (
          availability.includeQuickLook !== false && availability.hasPreview
        );
    }
  });

  if (available.includes(preferred)) {
    return [preferred, ...available.filter((action) => action !== preferred)];
  }
  return available;
}
