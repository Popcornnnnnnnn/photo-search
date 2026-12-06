import {
  Action,
  ActionPanel,
  Color,
  Detail,
  Icon,
  Keyboard,
  getPreferenceValues,
  open,
} from "@raycast/api";
import { pathToFileURL } from "node:url";
import { copyItemImage, openItemInPhotos } from "../lib/actions";
import {
  orderPhotoActions,
  resolveDefaultPhotoAction,
} from "../lib/photoActions";
import {
  buildDeepLink,
  copyableImagePath,
  previewImagePath,
} from "../lib/protocol";
import type {
  BridgePhotoItem,
  DefaultPhotoAction,
  ExtensionPreferences,
} from "../lib/types";

export interface PhotoDetailProps {
  item: BridgePhotoItem;
}

export function PhotoDetail({ item }: PhotoDetailProps) {
  const prefs = getPreferenceValues<ExtensionPreferences>();
  const defaultPhotoAction = resolveDefaultPhotoAction(
    prefs.defaultPhotoAction,
  );
  const previewPath = previewImagePath(item);
  const copyPath = copyableImagePath(item);
  const revealPath = previewPath || copyPath;
  const orderedPhotoActions = item.isVideo
    ? []
    : orderPhotoActions(defaultPhotoAction, {
        canOpenInPhotos: item.canOpenInPhotos,
        hasPreview: Boolean(previewPath),
        includeInspect: false,
        includeQuickLook: false,
      });
  const title = item.shortCaption || item.filename;
  const safeAlt = title.replace(/[[\]]/g, "");

  const markdownSections: string[] = [];
  if (previewPath) {
    markdownSections.push(`![${safeAlt}](${pathToFileURL(previewPath).href})`);
  }
  markdownSections.push(`## ${title}`);
  if (item.detailedDescription) {
    markdownSections.push(item.detailedDescription);
  }

  return (
    <Detail
      navigationTitle={title}
      markdown={markdownSections.join("\n\n")}
      metadata={
        <Detail.Metadata>
          <Detail.Metadata.Label
            title="Type"
            text={
              item.isVideo && item.displayDuration
                ? `${item.displayAssetType} (${item.displayDuration})`
                : item.displayAssetType
            }
          />
          <Detail.Metadata.Label
            title="Captured"
            text={item.displayCapturedAt || "Unknown"}
          />
          {item.width && item.height ? (
            <Detail.Metadata.Label
              title="Dimensions"
              text={`${item.width} × ${item.height}`}
            />
          ) : null}
          {item.matchLabel ? (
            <Detail.Metadata.TagList title="Match">
              <Detail.Metadata.TagList.Item
                text={item.matchLabel}
                color={item.matchVisual ? Color.Blue : Color.Green}
              />
            </Detail.Metadata.TagList>
          ) : null}
          {item.scene ? (
            <Detail.Metadata.Label title="Scene" text={item.scene} />
          ) : null}
          {item.topics.length > 0 ? (
            <Detail.Metadata.TagList title="Topics">
              {item.topics.slice(0, 10).map((topic, index) => (
                <Detail.Metadata.TagList.Item
                  key={`${topic}-${index}`}
                  text={topic}
                />
              ))}
            </Detail.Metadata.TagList>
          ) : null}
          {item.entities.length > 0 ? (
            <Detail.Metadata.TagList title="Entities">
              {item.entities.slice(0, 12).map((entity, index) => (
                <Detail.Metadata.TagList.Item
                  key={`${entity}-${index}`}
                  text={entity}
                  color={Color.SecondaryText}
                />
              ))}
            </Detail.Metadata.TagList>
          ) : null}
          <Detail.Metadata.Separator />
          <Detail.Metadata.Label title="Filename" text={item.filename} />
        </Detail.Metadata>
      }
      actions={
        <ActionPanel>
          <ActionPanel.Section>
            {item.isVideo ? (
              <>
                <Action
                  title="Play in Photo Search"
                  icon={Icon.Play}
                  onAction={() => open(buildDeepLink("asset", { id: item.id }))}
                />
                {item.canOpenInPhotos ? (
                  <Action
                    title="Open in Apple Photos"
                    icon={Icon.AppWindow}
                    shortcut={Keyboard.Shortcut.Common.Open}
                    onAction={() => void openItemInPhotos(item)}
                  />
                ) : null}
                {copyPath ? (
                  <Action
                    title="Copy Poster Frame"
                    icon={Icon.Clipboard}
                    shortcut={Keyboard.Shortcut.Common.Copy}
                    onAction={() => void copyItemImage(item)}
                  />
                ) : null}
              </>
            ) : (
              orderedPhotoActions.map(
                (action: DefaultPhotoAction, index: number) => {
                  switch (action) {
                    case "openInApplePhotos":
                      return (
                        <Action
                          key={action}
                          title="Open in Apple Photos"
                          icon={Icon.Image}
                          shortcut={
                            index === 0
                              ? undefined
                              : Keyboard.Shortcut.Common.Open
                          }
                          onAction={() => void openItemInPhotos(item)}
                        />
                      );
                    case "openInPhotoSearch":
                      return (
                        <Action
                          key={action}
                          title="Open in Photo Search"
                          icon={Icon.AppWindow}
                          shortcut={
                            index === 0 || index === 1
                              ? undefined
                              : { modifiers: ["cmd", "shift"], key: "return" }
                          }
                          onAction={() =>
                            void open(buildDeepLink("asset", { id: item.id }))
                          }
                        />
                      );
                    case "copyImage":
                      return (
                        <Action
                          key={action}
                          title="Copy Image"
                          icon={Icon.Clipboard}
                          shortcut={
                            index === 0
                              ? undefined
                              : Keyboard.Shortcut.Common.Copy
                          }
                          onAction={() => void copyItemImage(item)}
                        />
                      );
                    default:
                      return null;
                  }
                },
              )
            )}
          </ActionPanel.Section>
          <ActionPanel.Section>
            {item.shortCaption ? (
              <Action.CopyToClipboard
                title="Copy Caption"
                content={item.shortCaption}
                shortcut={Keyboard.Shortcut.Common.CopyName}
              />
            ) : null}
            {revealPath ? (
              <Action.ShowInFinder
                title="Show in Finder"
                path={revealPath}
                shortcut={Keyboard.Shortcut.Common.OpenWith}
              />
            ) : null}
          </ActionPanel.Section>
        </ActionPanel>
      }
    />
  );
}
