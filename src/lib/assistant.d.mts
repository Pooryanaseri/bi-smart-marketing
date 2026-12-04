export const TOOL_NAMES: string[];
export const TOOLS: { name: string; description: string; parameters: { type: 'object'; properties: Record<string, never>; additionalProperties: false } }[];
export const SYSTEM_PROMPT: string;
export function cleanMessage(text: unknown, max?: number): string | null;
export function ruleIntent(text: string): string;
export function ruleAnswer(tool: string, result: unknown, question?: string): string;
export function speakable(text: string): string;

export function actionsFor(tool: string, r: Record<string, unknown> | null | undefined): { label: string; href: string }[];
export function mergeActions(lists: { label: string; href: string }[][]): { label: string; href: string }[];

export function periodDays(message: string): number | null;
export function contextualQuestion(message: string, history?: {role: string; text: string}[]): string;
export function guideTopic(question: string): {label: string; href: string; reply: string};

export function productTerm(question: string): string | null;
export function reportEnd(question: string, asOf: string): string;
export function wantsGuidance(question: string): boolean;
export function comparisonWindows(question: string): (number | null)[] | null;
export function questionParts(message: string): string[];

export function salesItem(text: string): string | null;

export function requestedGoalMonths(question: string): number | null;

export function portfolioLimits(question: string): {minutes?:number; review?:number; cash?:number; margin?:number} | null;

export function portfolioRequest(message: string, history?: {role:string; text:string}[]): {months:number|null; limits:ReturnType<typeof portfolioLimits>} | undefined;

export function restockRequest(question:string): {cash:number|null} | undefined;
