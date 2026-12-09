export interface VerifyHmacWebhookOptions {
  rawBody: Buffer;
  timestamp: string | number;
  signature: string;
  secret: string;
  nowSeconds?: number;
  toleranceSeconds?: number;
}

export function verifyHmacWebhook(options: VerifyHmacWebhookOptions): boolean;
