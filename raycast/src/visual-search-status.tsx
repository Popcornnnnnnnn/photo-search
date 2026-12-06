import {
  Action,
  ActionPanel,
  Color,
  Icon,
  Keyboard,
  List,
  getPreferenceValues,
  open,
  openExtensionPreferences,
  showToast,
  Toast,
} from "@raycast/api";
import { useCallback, useEffect, useState } from "react";
import {
  PHOTO_SEARCH_REPO_URL,
  buildDeepLink,
  defaultSocketPath,
  formatBytes,
  getIndexingStatus,
  inspectEnvironment,
  loadEncoder,
  offloadEncoder,
  resumeIndexingSchedule,
  startCompanionInBackground,
  startIndexingNow,
  stopIndexingNow,
} from "./lib/protocol";
import type {
  BridgeIndexingStatus,
  EnvironmentStatus,
  ExtensionPreferences,
} from "./lib/types";

export default function Command() {
  const prefs = getPreferenceValues<ExtensionPreferences>();
  const [env, setEnv] = useState<EnvironmentStatus | null>(null);
  const [indexing, setIndexing] = useState<BridgeIndexingStatus | null>(null);
  const [isLoading, setIsLoading] = useState(true);

  const ensureBridge = useCallback(
    async (sock: string) => {
      const current = await inspectEnvironment(prefs.appPath, sock);
      if (current.socketReachable) return true;
      return startCompanionInBackground(prefs.appPath, sock);
    },
    [prefs.appPath],
  );

  const refresh = useCallback(async () => {
    setIsLoading(true);
    try {
      const sock = defaultSocketPath();
      const next = await inspectEnvironment(prefs.appPath, sock);
      setEnv(next);
      if (next.socketReachable) {
        try {
          const idx = await getIndexingStatus(sock);
          setIndexing(idx.ok ? (idx.indexing ?? null) : null);
        } catch {
          setIndexing(null);
        }
      } else {
        setIndexing(null);
      }
    } finally {
      setIsLoading(false);
    }
  }, [prefs.appPath]);

  useEffect(() => {
    void refresh();
  }, [refresh]);

  const handleStartBridge = async () => {
    const toast = await showToast({
      style: Toast.Style.Animated,
      title: "Starting Photo Search Bridge…",
    });
    try {
      const ok = await startCompanionInBackground(
        prefs.appPath,
        defaultSocketPath(),
      );
      if (!ok)
        throw new Error("Search bridge socket did not become reachable.");
      toast.style = Toast.Style.Success;
      toast.title = "Search Bridge Ready";
      await refresh();
    } catch (error) {
      toast.style = Toast.Style.Failure;
      toast.title = "Failed to Start Bridge";
      toast.message = error instanceof Error ? error.message : String(error);
    }
  };

  const handleWarmUp = async () => {
    const toast = await showToast({
      style: Toast.Style.Animated,
      title: "Loading Local Visual Model…",
    });
    try {
      const sock = defaultSocketPath();
      if (!env?.socketReachable) {
        const started = await startCompanionInBackground(prefs.appPath, sock);
        if (!started)
          throw new Error("Could not start Photo Search companion bridge.");
      }
      const res = await loadEncoder(sock);
      if (!res.ok) throw new Error(res.error || "Failed to load encoder.");
      toast.style = Toast.Style.Success;
      toast.title = "Visual Model Ready";
      toast.message = res.encoder?.residentBytes
        ? `${formatBytes(res.encoder.residentBytes)} resident`
        : undefined;
      await refresh();
    } catch (error) {
      toast.style = Toast.Style.Failure;
      toast.title = "Warm-Up Failed";
      toast.message = error instanceof Error ? error.message : String(error);
      await refresh();
    }
  };

  const handleOffload = async () => {
    const toast = await showToast({
      style: Toast.Style.Animated,
      title: "Offloading Visual Model…",
    });
    try {
      const res = await offloadEncoder(defaultSocketPath());
      if (!res.ok) throw new Error(res.error || "Failed to offload encoder.");
      toast.style = Toast.Style.Success;
      toast.title = "Visual Model Offloaded";
      await refresh();
    } catch (error) {
      toast.style = Toast.Style.Failure;
      toast.title = "Offload Failed";
      toast.message = error instanceof Error ? error.message : String(error);
    }
  };

  const handleStartIndexing = async () => {
    const toast = await showToast({
      style: Toast.Style.Animated,
      title: "Starting Background Indexing…",
      message: indexing?.providerModel || undefined,
    });
    try {
      const sock = defaultSocketPath();
      const ready = await ensureBridge(sock);
      if (!ready)
        throw new Error("Could not start Photo Search headless bridge.");
      const res = await startIndexingNow(sock);
      if (!res.ok)
        throw new Error(res.error || "Failed to start background indexing.");
      if (res.indexing) setIndexing(res.indexing);
      toast.style = Toast.Style.Success;
      const loading = res.indexing?.isLocalModel && !res.indexing?.modelLoaded;
      toast.title = loading
        ? "Loading Model & Starting Indexing"
        : "Indexing Started";
      toast.message = res.indexing
        ? `${res.indexing.providerModel}${res.indexing.pending > 0 ? ` · ${res.indexing.pending.toLocaleString()} queued` : ""}`
        : undefined;
      await refresh();
    } catch (error) {
      toast.style = Toast.Style.Failure;
      toast.title = "Could Not Start Indexing";
      toast.message = error instanceof Error ? error.message : String(error);
      await refresh();
    }
  };

  const handleStopIndexing = async () => {
    const toast = await showToast({
      style: Toast.Style.Animated,
      title: "Stopping Indexing & Unloading Model…",
    });
    try {
      const sock = defaultSocketPath();
      const ready = await ensureBridge(sock);
      if (!ready)
        throw new Error("Could not start Photo Search headless bridge.");
      const res = await stopIndexingNow(sock);
      if (!res.ok)
        throw new Error(res.error || "Failed to stop background indexing.");
      if (res.indexing) setIndexing(res.indexing);
      toast.style = Toast.Style.Success;
      toast.title = "Indexing Stopped & Model Unloaded";
      toast.message =
        res.indexing?.override === "paused"
          ? "Paused manually"
          : res.indexing?.overnightOnly
            ? `Back on overnight schedule (${res.indexing.windowLabel})`
            : undefined;
      await refresh();
    } catch (error) {
      toast.style = Toast.Style.Failure;
      toast.title = "Could Not Stop Indexing";
      toast.message = error instanceof Error ? error.message : String(error);
      await refresh();
    }
  };

  const handleResumeSchedule = async () => {
    const toast = await showToast({
      style: Toast.Style.Animated,
      title: "Resuming Indexing Schedule…",
    });
    try {
      const sock = defaultSocketPath();
      const ready = await ensureBridge(sock);
      if (!ready)
        throw new Error("Could not start Photo Search headless bridge.");
      const res = await resumeIndexingSchedule(sock);
      if (!res.ok)
        throw new Error(res.error || "Failed to resume indexing schedule.");
      if (res.indexing) setIndexing(res.indexing);
      toast.style = Toast.Style.Success;
      toast.title = "Overnight Schedule Resumed";
      await refresh();
    } catch (error) {
      toast.style = Toast.Style.Failure;
      toast.title = "Could Not Resume Schedule";
      toast.message = error instanceof Error ? error.message : String(error);
      await refresh();
    }
  };

  const ping = env?.pingResponse;
  const stats = ping?.stats;
  const encoder = ping?.encoder;

  const isIndexingActive = Boolean(
    indexing &&
    (indexing.workerRunning ||
      indexing.status === "running" ||
      indexing.override === "run_now" ||
      indexing.modelLoaded ||
      indexing.modelState === "loading"),
  );

  useEffect(() => {
    if (!isIndexingActive || !env?.socketReachable) return;
    const sock = defaultSocketPath();
    const timer = setInterval(() => {
      void getIndexingStatus(sock)
        .then((res) => {
          if (res.ok && res.indexing) setIndexing(res.indexing);
        })
        .catch(() => {
          // ignore transient poll errors
        });
    }, 3000);
    return () => clearInterval(timer);
  }, [isIndexingActive, env?.socketReachable]);

  let indexingLabel = env?.socketReachable ? "Checking…" : "Bridge Offline";
  let indexingColor = Color.SecondaryText;
  if (indexing) {
    if (indexing.stage === "loading_model" && indexing.status === "running") {
      indexingLabel = "Loading Model…";
      indexingColor = Color.Orange;
    } else if (indexing.workerRunning || indexing.status === "running") {
      indexingLabel =
        indexing.pending > 0
          ? `Indexing (${indexing.pending.toLocaleString()} left)`
          : "Indexing Now";
      indexingColor = Color.Green;
    } else if (indexing.override === "run_now" && indexing.pending > 0) {
      indexingLabel = `Running (${indexing.pending.toLocaleString()} left)`;
      indexingColor = Color.Green;
    } else if (indexing.override === "paused") {
      indexingLabel =
        indexing.pending > 0
          ? `Paused (${indexing.pending.toLocaleString()} queued)`
          : "Paused";
      indexingColor = Color.Yellow;
    } else if (indexing.pending === 0 && indexing.status === "complete") {
      indexingLabel = "Up to Date";
      indexingColor = Color.Green;
    } else if (
      indexing.stage === "scheduled_overnight" ||
      (indexing.overnightOnly && indexing.pending > 0)
    ) {
      indexingLabel = `Scheduled (${indexing.windowLabel})`;
      indexingColor = Color.Blue;
    } else {
      indexingLabel =
        indexing.pending > 0
          ? `${indexing.pending.toLocaleString()} Queued`
          : "Idle";
      indexingColor = Color.SecondaryText;
    }
  }

  const indexingSubtitleParts: string[] = [];
  if (indexing?.providerModel) {
    indexingSubtitleParts.push(indexing.providerModel);
  }
  if (
    indexing &&
    indexing.pending > 0 &&
    !indexing.workerRunning &&
    indexing.status !== "running" &&
    indexing.override !== "paused"
  ) {
    indexingSubtitleParts.push(`${indexing.pending.toLocaleString()} queued`);
  }
  const indexingSubtitle =
    indexingSubtitleParts.join(" · ") ||
    "Load the annotation model and start or stop indexing immediately";

  const indexingAccessories: List.Item.Accessory[] = [];
  if (indexing?.isLocalModel) {
    const modelState =
      indexing.modelState || (indexing.modelLoaded ? "loaded" : "unloaded");
    indexingAccessories.push({
      tag: {
        value:
          modelState === "loaded"
            ? "Model Loaded"
            : modelState === "loading"
              ? "Loading Model"
              : "Model Unloaded",
        color:
          modelState === "loaded"
            ? Color.Green
            : modelState === "loading"
              ? Color.Orange
              : Color.SecondaryText,
      },
    });
  }
  indexingAccessories.push({
    tag: { value: indexingLabel, color: indexingColor },
  });

  let encoderLabel = "Unknown (Bridge Offline)";
  let encoderColor = Color.SecondaryText;
  if (encoder) {
    if (!encoder.available || encoder.state === "unavailable") {
      encoderLabel = "Unavailable";
      encoderColor = Color.Red;
    } else if (encoder.state === "ready") {
      encoderLabel = `Ready (${formatBytes(encoder.residentBytes)} in RAM)`;
      encoderColor = Color.Green;
    } else if (encoder.state === "loading") {
      encoderLabel = `Loading (${Math.round(encoder.loadProgress * 100)}%)`;
      encoderColor = Color.Orange;
    } else {
      encoderLabel = "Offloaded (0 B)";
      encoderColor = Color.Yellow;
    }
  }

  return (
    <List isLoading={isLoading}>
      <List.Section title="Companion App & Index">
        <List.Item
          icon={Icon.AppWindow}
          title="Photo Search.app"
          subtitle={env?.appPath ?? "/Applications/Photo Search.app"}
          accessories={[
            {
              tag: {
                value: env?.appInstalled
                  ? ping?.appVersion || "Installed"
                  : "Not Installed",
                color: env?.appInstalled ? Color.Green : Color.Red,
              },
            },
          ]}
          actions={
            <ActionPanel>
              {env?.appInstalled ? (
                <Action
                  title="Open Photo Search"
                  icon={Icon.AppWindow}
                  onAction={() => void open(buildDeepLink("search", {}))}
                />
              ) : (
                <Action.OpenInBrowser
                  title="Open Photo Search on GitHub"
                  url={PHOTO_SEARCH_REPO_URL}
                />
              )}
              <Action
                title="Open Extension Preferences"
                icon={Icon.Gear}
                onAction={openExtensionPreferences}
              />
              <Action
                title="Refresh Status"
                icon={Icon.ArrowClockwise}
                shortcut={Keyboard.Shortcut.Common.Refresh}
                onAction={() => void refresh()}
              />
            </ActionPanel>
          }
        />

        <List.Item
          icon={Icon.Plug}
          title="Local Search Bridge Socket"
          subtitle={env?.socketPath}
          accessories={[
            {
              tag: {
                value: env?.socketReachable
                  ? ping?.hostKind === "daemon"
                    ? "Connected (Headless)"
                    : ping?.hostKind === "app"
                      ? "Connected (App)"
                      : "Connected"
                  : "Offline",
                color: env?.socketReachable ? Color.Green : Color.Orange,
              },
            },
          ]}
          actions={
            <ActionPanel>
              {!env?.socketReachable && env?.appInstalled ? (
                <Action
                  title="Start Headless Search Bridge"
                  icon={Icon.Play}
                  onAction={() => void handleStartBridge()}
                />
              ) : null}
              <Action
                title="Refresh Status"
                icon={Icon.ArrowClockwise}
                shortcut={Keyboard.Shortcut.Common.Refresh}
                onAction={() => void refresh()}
              />
            </ActionPanel>
          }
        />

        <List.Item
          icon={Icon.HardDrive}
          title="Local Photos & Videos Index"
          subtitle={env?.databasePath}
          accessories={[
            stats
              ? {
                  text: `${stats.indexed.toLocaleString()} / ${stats.total.toLocaleString()} indexed`,
                }
              : {
                  tag: {
                    value: env?.databaseAvailable
                      ? "Available (Bridge Offline)"
                      : "Missing",
                    color: env?.databaseAvailable ? Color.Blue : Color.Red,
                  },
                },
          ]}
          actions={
            <ActionPanel>
              <Action
                title="Open Photo Search"
                icon={Icon.AppWindow}
                onAction={() => void open(buildDeepLink("search", {}))}
              />
              <Action
                title="Refresh Status"
                icon={Icon.ArrowClockwise}
                shortcut={Keyboard.Shortcut.Common.Refresh}
                onAction={() => void refresh()}
              />
            </ActionPanel>
          }
        />
      </List.Section>

      <List.Section title="Background Indexing">
        {indexing?.syncRole === "reader" ? (
          <List.Item
            icon={Icon.Cloud}
            title="iCloud Reader Mac"
            subtitle="Indexing runs on your writer Mac and syncs here automatically"
            accessories={[{ tag: { value: "Reader Only", color: Color.Blue } }]}
            actions={
              <ActionPanel>
                <Action
                  title="Refresh Status"
                  icon={Icon.ArrowClockwise}
                  shortcut={Keyboard.Shortcut.Common.Refresh}
                  onAction={() => void refresh()}
                />
              </ActionPanel>
            }
          />
        ) : (
          <List.Item
            icon={isIndexingActive ? Icon.PlayFilled : Icon.Bolt}
            title={indexing?.providerName || "Background Photo Indexing"}
            subtitle={indexingSubtitle}
            accessories={indexingAccessories}
            actions={
              <ActionPanel>
                {isIndexingActive ? (
                  <Action
                    title="Stop & Unload Indexing"
                    icon={Icon.Stop}
                    onAction={() => void handleStopIndexing()}
                  />
                ) : env?.appInstalled ? (
                  <Action
                    title="Load Model & Start Indexing Now"
                    icon={Icon.Play}
                    onAction={() => void handleStartIndexing()}
                  />
                ) : null}
                {isIndexingActive && env?.appInstalled ? (
                  <Action
                    title="Load Model & Start Indexing Now"
                    icon={Icon.Play}
                    onAction={() => void handleStartIndexing()}
                  />
                ) : env?.appInstalled ? (
                  <Action
                    title="Stop & Unload Indexing"
                    icon={Icon.Stop}
                    onAction={() => void handleStopIndexing()}
                  />
                ) : null}
                {indexing?.override === "paused" && env?.appInstalled ? (
                  <Action
                    title="Resume Overnight Schedule"
                    icon={Icon.Clock}
                    onAction={() => void handleResumeSchedule()}
                  />
                ) : null}
                <Action
                  title="Refresh Status"
                  icon={Icon.ArrowClockwise}
                  shortcut={Keyboard.Shortcut.Common.Refresh}
                  onAction={() => void refresh()}
                />
              </ActionPanel>
            }
          />
        )}
      </List.Section>

      <List.Section title="Local Visual AI Encoder">
        <List.Item
          icon={Icon.MemoryChip}
          title="Qwen3-VL-Embedding-2B"
          subtitle={
            encoder?.loadStage ||
            "Powers hybrid semantic image and video search"
          }
          accessories={[{ tag: { value: encoderLabel, color: encoderColor } }]}
          actions={
            <ActionPanel>
              {encoder?.state === "ready" ? (
                <Action
                  title="Offload Visual Model"
                  icon={Icon.Eject}
                  onAction={() => void handleOffload()}
                />
              ) : env?.appInstalled ? (
                <Action
                  title="Warm up Visual Model"
                  icon={Icon.Bolt}
                  onAction={() => void handleWarmUp()}
                />
              ) : null}
              {encoder?.state !== "ready" &&
              env?.socketReachable &&
              encoder?.available ? (
                <Action
                  title="Offload Visual Model"
                  icon={Icon.Eject}
                  onAction={() => void handleOffload()}
                />
              ) : null}
              <Action
                title="Refresh Status"
                icon={Icon.ArrowClockwise}
                shortcut={Keyboard.Shortcut.Common.Refresh}
                onAction={() => void refresh()}
              />
            </ActionPanel>
          }
        />
      </List.Section>
    </List>
  );
}
