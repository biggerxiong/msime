// @vitest-environment jsdom
import { testHost } from "../support/host";
import {
  openVoiceServiceConfig,
  settingsFormReady,
  saveSettingsNow,
} from "../support/settings-form";
import { afterEach, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import {
  ASR_PROVIDER_DEFAULTS,
  SettingsPage,
  type ProviderCredentialClient,
  type ProviderCredentialStatus,
  type SettingsClient,
  type Snapshot,
} from "@msime/ui";

afterEach(cleanup);

const base: Snapshot = {
  format_version: 1,
  revision: 4,
  preferences: {
    scheme: "quanpin",
    shuangpin_profile: "xiaohe",
    candidate_page_size: 5,
    learning: true,
    chinese_punctuation: true,
  },
};

function mount(client: Partial<SettingsClient>) {
  return render(<SettingsPage client={{ load: async () => base, save: vi.fn(), ...client }} />);
}

async function openVoice() {
  await settingsFormReady();
  fireEvent.click(screen.getByRole("button", { name: "语音输入" }));
  return screen.getByRole("combobox", { name: "识别服务" }) as HTMLSelectElement;
}

// The Linux voice provider builds ASR_PROVIDERS = {openai, groq, siliconflow, everyapi,
// mistral, bailian, zhipu, minimax, custom, doubao}. Anything else makes select_profile return
// None and every recording fail
// with ok=false. Keep this list in step with that script, the shared C++ provider table and
// the mobile transport's accepted set; an option no backend implements is a dead menu entry.
const REACHABLE = [
  "doubao",
  "siliconflow",
  "openai",
  "groq",
  "everyapi",
  "mistral",
  "bailian",
  "zhipu",
  "minimax",
  "custom",
  "tencent",
];

test("macOS system recognition is configurable without cloud ASR fields", async () => {
  const save = vi
    .fn()
    .mockImplementation(async (_revision, preferences) => ({ ...base, revision: 5, preferences }));
  mount({
    save,
    host: testHost({ platform: "macos" }),
    load: async () => ({
      ...base,
      preferences: {
        ...base.preferences,
        voice_input: {
          enabled: true,
          language: "auto",
          asr_provider: "openai",
          asr_token: "synthetic-only",
          asr_endpoint: "https://api.openai.com/v1/audio/transcriptions",
          asr_model: "whisper-1",
        },
      },
    }),
  });
  const select = await openVoice();
  expect(Array.from(select.options).map((option) => option.value)).toContain("system");
  fireEvent.change(select, { target: { value: "system" } });
  expect(screen.getByText(/首次使用需授予麦克风和语音识别权限/)).toBeTruthy();
  expect(screen.queryByRole("textbox", { name: "识别接口地址" })).toBeNull();
  expect(screen.queryByRole("textbox", { name: "识别模型" })).toBeNull();
  expect(screen.queryByLabelText("识别 API Token")).toBeNull();
  expect(screen.queryByRole("textbox", { name: "Doubao 资源 ID" })).toBeNull();
  expect((screen.getByRole("combobox", { name: "识别语言" }) as HTMLInputElement).value).toBe(
    "zh-CN",
  );
  // 结果提交策略在「识别与输入」标签里；润色收在「服务配置」子视图里，系统识别没有密钥要填，这一行不写状态。
  fireEvent.change(screen.getByRole("combobox", { name: "结果提交策略" }), {
    target: { value: "ctrl_v" },
  });
  expect(
    screen.getByRole("button", { name: "服务配置" }).getAttribute("aria-describedby"),
  ).toBeNull();
  openVoiceServiceConfig();
  expect(screen.getByRole("switch", { name: "启用文本润色" })).toBeTruthy();

  saveSettingsNow();
  await vi.waitFor(() => expect(save).toHaveBeenCalled());
  expect(save.mock.calls[0][1].voice_input).toMatchObject({
    asr_provider: "system",
    commit_mode: "ctrl_v",
    asr_token: "",
    asr_endpoint: "",
    asr_model: "",
    asr_tokens: { openai: "synthetic-only" },
  });
});

test("a stored system provider is preserved on macOS and Windows and marked unavailable elsewhere", async () => {
  for (const platform of ["macos", "windows", "linux"]) {
    mount({
      host: testHost({ platform }),
      load: async () => ({
        ...base,
        preferences: {
          ...base.preferences,
          voice_input: { enabled: true, language: "zh-CN", asr_provider: "system" },
        },
      }),
    });
    const select = await openVoice();
    expect(select.value).toBe("system");
    expect(Array.from(select.options).find((option) => option.value === "system")?.disabled).toBe(
      platform === "linux",
    );
    cleanup();
  }
});

// 桌面和鸿蒙的设置页都注入本地模型客户端（`apps/desktop/src/main.tsx`、`apps/harmony/src/main.tsx`），下拉里因此有「本地模型（离线）」。
const localVoiceModels: NonNullable<SettingsClient["localVoiceModels"]> = {
  list: async () => ({ models: [], default: "", root: "" }),
  install: async () => "",
  cancel: async () => false,
  remove: async () => {},
  onProgress: async () => () => {},
};

test("the recognition dropdown only offers providers a backend implements", async () => {
  mount({ localVoiceModels });
  const select = await openVoice();
  const offered = Array.from(select.options).map((option) => option.value);
  expect(offered.sort()).toEqual([...REACHABLE, "local"].sort());
  // These two shipped for a while and no backend has ever implemented them.
  expect(offered).not.toContain("local_whisper");
  expect(offered).not.toContain("cloud");
});

test("the default recognition provider is the offline local model the dropdown offers", async () => {
  mount({ localVoiceModels });
  const select = await openVoice();
  expect(select.value).toBe("local");
  // A default outside the option list would render as an empty selection or a disabled entry.
  expect(Array.from(select.options).find((option) => option.value === "local")?.disabled).toBe(
    false,
  );
});

test("a stored provider selection round-trips through save", async () => {
  const save = vi
    .fn()
    .mockImplementation(async (_revision, preferences) => ({ ...base, revision: 5, preferences }));
  mount({ save });
  const select = await openVoice();
  fireEvent.change(select, { target: { value: "siliconflow" } });
  saveSettingsNow();
  await vi.waitFor(() => expect(save).toHaveBeenCalled());
  expect(save.mock.calls[0][1].voice_input.asr_provider).toBe("siliconflow");
});

const emptyCredentials: ProviderCredentialStatus = {
  ai: [],
  aiInvalid: false,
  tencent: null,
  tencentInvalid: false,
  voiceAsr: [],
  voicePolish: [],
  voiceInvalid: false,
};

function credentialClient(): ProviderCredentialClient {
  return {
    status: async () => emptyCredentials,
    saveAi: async () => emptyCredentials,
    clearAi: async () => emptyCredentials,
    saveTencent: async () => emptyCredentials,
    clearTencent: async () => emptyCredentials,
    saveVoice: async () => ({ status: emptyCredentials, serviceUpdated: false }),
    clearVoice: async () => ({ status: emptyCredentials, serviceUpdated: true }),
  };
}

const tencentPreferences: Snapshot = {
  ...base,
  preferences: {
    ...base.preferences,
    voice_input: {
      enabled: true,
      language: "zh-CN",
      asr_provider: "tencent",
      asr_endpoint: "wss://asr.cloud.tencent.com/asr/v2",
      asr_model: "Hy-ASR-3.0-preview",
      asr_token: "synthetic-tencent-secret-key",
      asr_tokens: {
        tencent: "synthetic-tencent-secret-key",
        openai: "synthetic-openai-token",
      },
      tencent_app_id: "1259220000",
      tencent_secret_id: "AKIDsyntheticSecretId",
      polish_provider: "openai",
      polish_token: "synthetic-polish-token",
    },
  },
};

test("a stored Tencent provider is a normal recognition option with its own fields", async () => {
  const platforms = ["macos", "linux", "harmony"] as const;
  for (const platform of platforms) {
    const listVoiceCaptureDevices = vi
      .fn()
      .mockResolvedValue([{ backend: "default", id: "synthetic-mic", label: "合成麦克风" }]);
    mount({
      load: async () => tencentPreferences,
      host: testHost({
        platform,
        voice_capture_devices: true,
        voice_capture_backends: false,
        ...(platform === "harmony"
          ? { mobile_settings: false, panel_windows: true, ai_generation: true }
          : {}),
      }),
      testApiCredential: vi.fn(),
      providerCredentials: platform === "linux" ? credentialClient() : undefined,
      listVoiceCaptureDevices,
    });

    const select = await openVoice();
    expect(select.value).toBe("tencent");
    const current = Array.from(select.options).find((option) => option.value === "tencent");
    expect(current?.textContent).toBe("腾讯云 · 混元");
    expect(current?.disabled).toBe(false);
    expect(
      Array.from(select.options).some((option) => option.value === "doubao" && !option.disabled),
    ).toBe(true);
    expect(screen.queryByRole("option", { name: /当前 HarmonyOS 版本不可用/ })).toBeNull();
    expect(screen.queryByText(/腾讯云语音识别…/)).toBeNull();
    expect(screen.queryByText(/设置顶部的「腾讯云语音」/)).toBeNull();
    expect(screen.getByRole("switch", { name: "启用语音输入" })).toBeTruthy();

    fireEvent.click(screen.getByRole("tab", { name: "录音行为" }));
    const microphone = screen.getByRole("combobox", { name: "麦克风" });
    await vi.waitFor(() =>
      expect(within(microphone).getByRole("option", { name: "合成麦克风" })).toBeTruthy(),
    );
    fireEvent.click(screen.getByRole("tab", { name: "识别与输入" }));

    fireEvent.click(screen.getByRole("button", { name: "服务配置" }));
    expect(screen.queryByLabelText("识别 API Token")).toBeNull();
    expect(screen.queryByLabelText("识别接口地址")).toBeNull();
    expect(screen.getByLabelText("识别模型")).toBeTruthy();
    if (platform === "linux") {
      const credentials = screen.getByRole("group", { name: "语音识别凭据" });
      expect(within(credentials).getByLabelText("腾讯云 AppID")).toBeTruthy();
      expect(within(credentials).getByLabelText("腾讯云 SecretID")).toBeTruthy();
      expect(within(credentials).getByLabelText("腾讯云 SecretKey")).toBeTruthy();
      expect(within(credentials).getByRole("button", { name: "保存识别凭据" })).toBeTruthy();
    } else {
      expect(screen.queryByRole("group", { name: "语音识别凭据" })).toBeNull();
      expect(screen.getByLabelText("腾讯云 AppID")).toBeTruthy();
      expect(screen.getByLabelText("腾讯云 SecretID")).toBeTruthy();
      expect(screen.getByLabelText("腾讯云 SecretKey")).toBeTruthy();
      expect(screen.getByRole("button", { name: "测试腾讯云识别配置" })).toBeTruthy();
    }
    expect(screen.getByRole("switch", { name: "启用文本润色" })).toBeTruthy();
    cleanup();
  }
});

test("macOS switching away from Tencent keeps its IDs and token slot in the saved document", async () => {
  const save = vi.fn().mockImplementation(async (_revision, preferences) => ({
    ...tencentPreferences,
    revision: 5,
    preferences,
  }));
  mount({
    save,
    host: testHost({ platform: "macos" }),
    load: async () => tencentPreferences,
  });
  const select = await openVoice();
  fireEvent.change(select, { target: { value: "doubao" } });
  saveSettingsNow();
  await vi.waitFor(() => expect(save).toHaveBeenCalled());
  expect(save.mock.calls[0][1].voice_input).toMatchObject({
    asr_provider: "doubao",
    asr_endpoint: ASR_PROVIDER_DEFAULTS.doubao.endpoint,
    asr_model: ASR_PROVIDER_DEFAULTS.doubao.model,
    asr_token: "",
    asr_tokens: {
      tencent: "synthetic-tencent-secret-key",
      openai: "synthetic-openai-token",
    },
    tencent_app_id: "1259220000",
    tencent_secret_id: "AKIDsyntheticSecretId",
  });
});

test("Linux offers the voice credential form for Tencent without a custom endpoint", async () => {
  mount({
    load: async () => tencentPreferences,
    host: testHost({ platform: "linux" }),
    providerCredentials: credentialClient(),
    testApiCredential: vi.fn(),
  });
  await openVoice();
  fireEvent.click(screen.getByRole("button", { name: "服务配置" }));
  const credentials = screen.getByRole("group", { name: "语音识别凭据" });
  expect(within(credentials).getByRole("button", { name: "保存识别凭据" })).toBeTruthy();
  expect(within(credentials).getByLabelText("腾讯云 AppID")).toBeTruthy();
  expect(within(credentials).getByLabelText("腾讯云 SecretID")).toBeTruthy();
  expect(within(credentials).getByLabelText("腾讯云 SecretKey")).toBeTruthy();
  expect(within(credentials).queryByLabelText("识别接口地址")).toBeNull();
  expect(screen.queryByLabelText("识别 API Token")).toBeNull();
});
