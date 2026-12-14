import crypto from 'node:crypto';
import { Router } from 'express';
import rateLimit from 'express-rate-limit';
import { config } from '../config.js';
import { odooKw, resetOdooSession } from '../services/odoo.js';

// Seasonal prize wheel.
//
// Each customer gets a personal link, /g/<token>, where the token is their
// Odoo partner id in base36 followed by six characters of an HMAC over that
// id. Without GIFT_SECRET nobody can mint a link, and a tampered id fails the
// signature, so the link is not guessable from someone else's.
//
// The PRIZE IS CHOSEN HERE, never in the browser, and Odoo records it: the
// page is a presentation of a decision the server already made, so re-spinning
// or editing the page cannot change the outcome. Odoo also enforces one spin
// per partner — a second call returns the prize already awarded.

export const giftRouter = Router();

const giftLimiter = rateLimit({
  windowMs: 10 * 60 * 1000,
  limit: 30,
  standardHeaders: true,
  legacyHeaders: false,
});

function sign(partnerId) {
  return crypto
    .createHmac('sha256', config.gift.secret)
    .update(String(partnerId))
    .digest('base64url')
    .slice(0, 6);
}

/** Build the token for a partner id. Used only by the admin link endpoint. */
export function giftToken(partnerId) {
  return Number(partnerId).toString(36) + sign(partnerId);
}

/** Recover the partner id from a token, or null if it is not ours. */
function partnerIdFromToken(token) {
  if (!config.gift.secret) return null;

  const match = /^([0-9a-z]+)([A-Za-z0-9_-]{6})$/.exec(String(token ?? ''));
  if (!match) return null;

  const partnerId = Number.parseInt(match[1], 36);
  if (!Number.isSafeInteger(partnerId) || partnerId <= 0) return null;

  const expected = Buffer.from(sign(partnerId));
  const given = Buffer.from(match[2]);
  return expected.length === given.length && crypto.timingSafeEqual(expected, given)
    ? partnerId
    : null;
}

/** Weighted draw from GIFT_WHEEL_ODDS, using the CSPRNG rather than Math.random. */
function pickPrize() {
  const odds = config.gift.odds;
  const total = odds.reduce((sum, [, weight]) => sum + weight, 0);
  if (total <= 0) return odds[0]?.[0] ?? '500';

  let roll = crypto.randomInt(0, total);
  for (const [prize, weight] of odds) {
    if (roll < weight) return prize;
    roll -= weight;
  }
  return odds[0][0];
}

/**
 * Shared entry check. Returns the partner id, or null having already answered.
 * Deliberately gives the same 404 for a malformed token and a bad signature:
 * telling them apart would let someone probe for valid partner ids.
 */
function guard(req, res) {
  if (Date.now() >= config.gift.endsAt) {
    res.status(410).json({ error: 'ended' });
    return null;
  }

  const partnerId = partnerIdFromToken(req.body?.token);
  if (!partnerId) {
    res.status(404).json({ error: 'bad_link' });
    return null;
  }
  return partnerId;
}

giftRouter.post('/status', giftLimiter, async (req, res) => {
  const partnerId = guard(req, res);
  if (!partnerId) return;

  try {
    const status = await odooKw('res.partner', 'nvg_ny_wheel_status', [partnerId]);
    if (!status?.exists) return res.status(404).json({ error: 'bad_link' });
    return res.json(status);
  } catch (error) {
    resetOdooSession();
    console.error(`[api] gift status failed: ${error.message}`);
    return res.status(502).json({ error: 'try_later' });
  }
});

giftRouter.post('/spin', giftLimiter, async (req, res) => {
  const partnerId = guard(req, res);
  if (!partnerId) return;

  try {
    const result = await odooKw('res.partner', 'nvg_ny_wheel_award', [partnerId, pickPrize()]);
    console.log(`[api] gift spin partner=${partnerId} prize=${result?.prize}${result?.already ? ' (repeat)' : ''}`);
    return res.json(result);
  } catch (error) {
    resetOdooSession();
    console.error(`[api] gift spin failed: ${error.message}`);
    return res.status(502).json({ error: 'try_later' });
  }
});

// Staff endpoint for minting a link. 404 rather than 401 when the key is wrong
// or unset, so the endpoint is invisible to anyone who does not already have it.
giftRouter.get('/link/:partnerId', (req, res) => {
  // Compare as bytes: a multi-byte header would make equal string lengths
  // produce unequal buffers, and timingSafeEqual throws on a length mismatch.
  const key = Buffer.from(config.gift.adminKey ?? '');
  const given = Buffer.from(String(req.headers['x-admin-key'] ?? ''));
  if (key.length === 0 || given.length !== key.length || !crypto.timingSafeEqual(given, key)) {
    return res.status(404).end();
  }

  const partnerId = Number.parseInt(req.params.partnerId, 10);
  if (!Number.isSafeInteger(partnerId) || partnerId <= 0) {
    return res.status(400).json({ error: 'bad_partner_id' });
  }

  return res.json({ link: `${config.gift.linkBase}/g/${giftToken(partnerId)}` });
});
