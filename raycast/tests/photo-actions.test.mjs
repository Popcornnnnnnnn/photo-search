import assert from "node:assert/strict";
import test from "node:test";
import {
  DEFAULT_PHOTO_ACTION,
  PHOTO_ACTION_ORDER,
  orderPhotoActions,
  resolveDefaultPhotoAction,
} from "../src/lib/photoActions.ts";

test("resolveDefaultPhotoAction defaults to openInApplePhotos and accepts valid actions", () => {
  assert.equal(DEFAULT_PHOTO_ACTION, "openInApplePhotos");
  assert.equal(resolveDefaultPhotoAction(undefined), "openInApplePhotos");
  assert.equal(resolveDefaultPhotoAction(""), "openInApplePhotos");
  assert.equal(resolveDefaultPhotoAction("unknownAction"), "openInApplePhotos");

  for (const action of PHOTO_ACTION_ORDER) {
    assert.equal(resolveDefaultPhotoAction(action), action);
  }
});

test("orderPhotoActions places openInApplePhotos first by default in grid mode", () => {
  assert.deepEqual(
    orderPhotoActions("openInApplePhotos", {
      canOpenInPhotos: true,
      hasPreview: true,
      includeInspect: true,
      includeQuickLook: true,
    }),
    ["openInApplePhotos", "openInPhotoSearch", "copyImage", "inspect", "quickLook"],
  );
});

test("orderPhotoActions promotes each configured default to index 0 with no duplicates", () => {
  const availability = {
    canOpenInPhotos: true,
    hasPreview: true,
    includeInspect: true,
    includeQuickLook: true,
  };

  for (const preferred of PHOTO_ACTION_ORDER) {
    const ordered = orderPhotoActions(preferred, availability);
    assert.equal(ordered[0], preferred);
    assert.equal(ordered.length, PHOTO_ACTION_ORDER.length);
    assert.equal(new Set(ordered).size, PHOTO_ACTION_ORDER.length);
  }
});

test("orderPhotoActions falls back cleanly when item cannot open in Apple Photos", () => {
  assert.deepEqual(
    orderPhotoActions("openInApplePhotos", {
      canOpenInPhotos: false,
      hasPreview: true,
      includeInspect: true,
      includeQuickLook: true,
    }),
    ["openInPhotoSearch", "copyImage", "inspect", "quickLook"],
  );
});

test("orderPhotoActions falls back cleanly when quickLook is preferred without a preview", () => {
  assert.deepEqual(
    orderPhotoActions("quickLook", {
      canOpenInPhotos: true,
      hasPreview: false,
      includeInspect: true,
      includeQuickLook: true,
    }),
    ["openInApplePhotos", "openInPhotoSearch", "copyImage", "inspect"],
  );

  assert.deepEqual(
    orderPhotoActions("quickLook", {
      canOpenInPhotos: false,
      hasPreview: false,
      includeInspect: true,
      includeQuickLook: true,
    }),
    ["openInPhotoSearch", "copyImage", "inspect"],
  );
});

test("orderPhotoActions omits inspect and quickLook in detail view and falls back appropriately", () => {
  assert.deepEqual(
    orderPhotoActions("openInApplePhotos", {
      canOpenInPhotos: true,
      hasPreview: true,
      includeInspect: false,
      includeQuickLook: false,
    }),
    ["openInApplePhotos", "openInPhotoSearch", "copyImage"],
  );

  assert.deepEqual(
    orderPhotoActions("copyImage", {
      canOpenInPhotos: true,
      hasPreview: true,
      includeInspect: false,
      includeQuickLook: false,
    }),
    ["copyImage", "openInApplePhotos", "openInPhotoSearch"],
  );

  assert.deepEqual(
    orderPhotoActions("inspect", {
      canOpenInPhotos: true,
      hasPreview: true,
      includeInspect: false,
      includeQuickLook: false,
    }),
    ["openInApplePhotos", "openInPhotoSearch", "copyImage"],
  );

  assert.deepEqual(
    orderPhotoActions("quickLook", {
      canOpenInPhotos: false,
      hasPreview: true,
      includeInspect: false,
      includeQuickLook: false,
    }),
    ["openInPhotoSearch", "copyImage"],
  );
});
