import { readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { writeFileAtomic } from "../atomic.ts";
import { dataHome } from "../data-dir.ts";

const DEFAULT_DAILY_LIMIT = 100;
const DEFAULT_RPM_LIMIT = 10;
const WINDOW_MS = 60_000;

interface DailyUsage {
  date: string;
  count: number;
}

const recentCalls: number[] = [];

function todayUtc(): string {
  return new Date().toISOString().slice(0, 10);
}

function parseLimit(raw: string | undefined, fallback: number): number {
  if (raw === undefined || raw.trim() === "") return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n >= 0 ? Math.floor(n) : fallback;
}

function usageFilePath(): string {
  return join(dataHome(), "gemini-tts-usage.json");
}

function readDailyUsage(): DailyUsage {
  const today = todayUtc();
  try {
    const parsed = JSON.parse(readFileSync(usageFilePath(), "utf8")) as Partial<DailyUsage>;
    if (parsed.date === today && typeof parsed.count === "number" && parsed.count >= 0) {
      return { date: today, count: parsed.count };
    }
  } catch {
    // Missing or unreadable file starts a fresh daily counter.
  }
  return { date: today, count: 0 };
}

function pruneWindow(now: number): void {
  while (recentCalls.length > 0 && now - recentCalls[0] >= WINDOW_MS) {
    recentCalls.shift();
  }
}

/**
 * Checks whether Gemini TTS is within the configured local daily and per-minute limits.
 */
export function canUseGeminiTts(now = Date.now()): boolean {
  const dailyLimit = parseLimit(process.env.OMB_GEMINI_TTS_DAILY_LIMIT, DEFAULT_DAILY_LIMIT);
  const rpmLimit = parseLimit(process.env.OMB_GEMINI_TTS_RPM_LIMIT, DEFAULT_RPM_LIMIT);
  pruneWindow(now);
  if (rpmLimit > 0 && recentCalls.length >= rpmLimit) return false;
  if (dailyLimit > 0 && readDailyUsage().count >= dailyLimit) return false;
  return true;
}

/**
 * Records a Gemini TTS request against the local per-minute and daily counters.
 */
export function recordGeminiTtsCall(now = Date.now()): void {
  pruneWindow(now);
  recentCalls.push(now);
  const current = readDailyUsage();
  const next: DailyUsage = { date: current.date, count: current.count + 1 };
  try {
    writeFileAtomic(usageFilePath(), JSON.stringify(next));
  } catch {
    // Non-fatal if the data directory is temporarily unavailable.
  }
}

export function resetGeminiTtsWindowForTest(): void {
  recentCalls.length = 0;
  rmSync(usageFilePath(), { force: true });
}
