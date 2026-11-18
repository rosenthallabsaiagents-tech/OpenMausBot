import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { canUseGeminiTts, recordGeminiTtsCall, resetGeminiTtsWindowForTest } from "./gemini-budget.ts";

describe("gemini-budget", () => {
  let tempDir: string;
  const origDataDir = process.env.OMB_DATA_DIR;
  const origDaily = process.env.OMB_GEMINI_TTS_DAILY_LIMIT;
  const origRpm = process.env.OMB_GEMINI_TTS_RPM_LIMIT;

  beforeEach(() => {
    tempDir = mkdtempSync(join(tmpdir(), "omb-gemini-budget-"));
    process.env.OMB_DATA_DIR = tempDir;
    delete process.env.OMB_GEMINI_TTS_DAILY_LIMIT;
    delete process.env.OMB_GEMINI_TTS_RPM_LIMIT;
    resetGeminiTtsWindowForTest();
  });

  afterEach(() => {
    if (origDataDir === undefined) delete process.env.OMB_DATA_DIR;
    else process.env.OMB_DATA_DIR = origDataDir;
    if (origDaily === undefined) delete process.env.OMB_GEMINI_TTS_DAILY_LIMIT;
    else process.env.OMB_GEMINI_TTS_DAILY_LIMIT = origDaily;
    if (origRpm === undefined) delete process.env.OMB_GEMINI_TTS_RPM_LIMIT;
    else process.env.OMB_GEMINI_TTS_RPM_LIMIT = origRpm;
    rmSync(tempDir, { recursive: true, force: true });
  });

  it("enforces RPM limit and resets after 60s", () => {
    process.env.OMB_GEMINI_TTS_RPM_LIMIT = "2";
    process.env.OMB_GEMINI_TTS_DAILY_LIMIT = "10";
    const t0 = 1_000_000;
    expect(canUseGeminiTts(t0)).toBe(true);
    recordGeminiTtsCall(t0);
    recordGeminiTtsCall(t0 + 1_000);
    expect(canUseGeminiTts(t0 + 2_000)).toBe(false);
    expect(canUseGeminiTts(t0 + 60_001)).toBe(true);
  });

  it("enforces daily limit across calls", () => {
    process.env.OMB_GEMINI_TTS_RPM_LIMIT = "0";
    process.env.OMB_GEMINI_TTS_DAILY_LIMIT = "2";
    const t0 = 2_000_000;
    expect(canUseGeminiTts(t0)).toBe(true);
    recordGeminiTtsCall(t0);
    expect(canUseGeminiTts(t0 + 1)).toBe(true);
    recordGeminiTtsCall(t0 + 2);
    expect(canUseGeminiTts(t0 + 3)).toBe(false);
  });
});
