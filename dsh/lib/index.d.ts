export declare const name: 'handoff-control'
export declare const inject: readonly string[]
export declare function normalizeConfig(raw?: Record<string, unknown>): Record<string, unknown>
export declare function createUserMessage(input: Record<string, unknown>): Record<string, unknown>
export declare function judgeTurn(options: Record<string, unknown>): Promise<Record<string, unknown> | undefined>
export declare function apply(ctx: unknown, config?: Record<string, unknown>): void
