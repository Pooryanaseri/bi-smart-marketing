export function guidanceTopic(question: string): string | undefined;
export function requestGuidance(topic: string, env: NodeJS.ProcessEnv, deadline: number, send?: typeof fetch): Promise<{reply?: string; reason?: string}>;
