export const TOOL_NAMES: string[];
export const TOOLS: { name: string; description: string; input_schema: { type: 'object'; properties: Record<string, never>; additionalProperties: false }; strict: true }[];
export const SYSTEM_PROMPT: string;
export function cleanMessage(text: unknown, max?: number): string | null;
export function ruleIntent(text: string): string;
export function ruleAnswer(tool: string, result: unknown): string;
export function speakable(text: string): string;
