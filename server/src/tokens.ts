// Access tokens: `t1.<b64url payload>.<b64url sig>` — ES256 (P-256) via WebCrypto.
// (SPEC prefers Ed25519; ES256 is the documented fallback — universally supported
// in workerd. Payload: { sub, dev, iat, exp } in seconds. TTL 15 min.)

import { b64url, b64urlDecode } from "./util.ts";

export interface TokenClaims {
  sub: string;
  dev: string;
  iat: number;
  exp: number;
}

const ALG = { name: "ECDSA", namedCurve: "P-256" } as const;
const SIG = { name: "ECDSA", hash: "SHA-256" } as const;

let privKey: CryptoKey | null = null;
let pubKey: CryptoKey | null = null;

async function getPriv(jwk: string): Promise<CryptoKey> {
  if (!privKey) {
    privKey = await crypto.subtle.importKey("jwk", JSON.parse(jwk), ALG, false, ["sign"]);
  }
  return privKey;
}

async function getPub(jwk: string): Promise<CryptoKey> {
  if (!pubKey) {
    pubKey = await crypto.subtle.importKey("jwk", JSON.parse(jwk), ALG, false, ["verify"]);
  }
  return pubKey;
}

export const ACCESS_TTL_S = 15 * 60;

export async function signAccess(privateJwk: string, sub: string, dev: string): Promise<{ token: string; exp: number }> {
  const iat = Math.floor(Date.now() / 1000);
  const exp = iat + ACCESS_TTL_S;
  const claims: TokenClaims = { sub, dev, iat, exp };
  const payload = b64url(new TextEncoder().encode(JSON.stringify(claims)));
  const key = await getPriv(privateJwk);
  const sig = await crypto.subtle.sign(SIG, key, new TextEncoder().encode(payload));
  return { token: `t1.${payload}.${b64url(sig)}`, exp };
}

export async function verifyAccess(publicJwk: string, token: string): Promise<TokenClaims | null> {
  const parts = token.split(".");
  if (parts.length !== 3 || parts[0] !== "t1") return null;
  try {
    const key = await getPub(publicJwk);
    const ok = await crypto.subtle.verify(
      SIG, key, b64urlDecode(parts[2]), new TextEncoder().encode(parts[1]));
    if (!ok) return null;
    const claims = JSON.parse(new TextDecoder().decode(b64urlDecode(parts[1]))) as TokenClaims;
    if (typeof claims.sub !== "string" || typeof claims.exp !== "number") return null;
    if (claims.exp <= Math.floor(Date.now() / 1000)) return null;
    return claims;
  } catch {
    return null;
  }
}
