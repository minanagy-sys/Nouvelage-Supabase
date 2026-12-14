import crypto from 'node:crypto';
import { Router } from 'express';
import rateLimit from 'express-rate-limit';
import { config } from '../config.js';
import { query } from '../db.js';
import { createBooking } from '../repositories/bookings.js';
import { odooConfigured, odooKw, resetOdooSession, websiteSource } from '../services/odoo.js';

// Public write endpoints: bookings (appointment requests + checkout orders)
// and the contact form. Submitter IPs are stored only as salted SHA-256
// hashes — enough to spot abuse, never the raw address.
export const leadsRouter = Router();

const submitLimiter = rateLimit({
  windowMs: 10 * 60 * 1000,
  limit: 20,
  standardHeaders: true,
  legacyHeaders: false,
});

function hashIp(req) {
  const ip = req.ip ?? '';
  if (!ip) return null;
  return crypto.createHash('sha256').update(`${config.ipHashSalt}:${ip}`).digest('hex');
}

const MAX = { short: 300, long: 5000 };
const clip = (value, max) =>
  value === null || value === undefined ? null : String(value).slice(0, max);

leadsRouter.post('/bookings', submitLimiter, async (req, res, next) => {
  try {
    const body = req.body ?? {};
    if (!clip(body.phone, MAX.short) && !clip(body.email, MAX.short)) {
      return res.status(400).json({ error: 'A phone number or email is required' });
    }

    const booking = await createBooking(
      {
        name: clip(body.name, MAX.short),
        email: clip(body.email, MAX.short),
        phone: clip(body.phone, MAX.short),
        birthday: clip(body.birthday, MAX.short),
        branch: clip(body.branch, MAX.short),
        doctor: clip(body.doctor, MAX.short),
        treatment: clip(body.treatment, MAX.short),
        message: clip(body.message, MAX.long),
        source: clip(body.source, 50) ?? 'checkout',
        items: Array.isArray(body.items) ? body.items : null,
        total_amount: Number.isFinite(Number(body.total_amount)) ? Number(body.total_amount) : null,
      },
      hashIp(req),
    );

    res.status(201).json({ booking });
  } catch (error) { next(error); }
});

leadsRouter.post('/contact', submitLimiter, async (req, res, next) => {
  try {
    const body = req.body ?? {};
    const name = clip(body.name, MAX.short);
    const email = clip(body.email, MAX.short);
    const message = clip(body.message, MAX.long);
    if (!name || !email || !message) {
      return res.status(400).json({ error: 'name, email and message are required' });
    }

    await query(
      `INSERT INTO contact_submissions
         (id, name, email, phone, subject, message, preferred_branch, preferred_service, status, ip_hash)
       VALUES
         (:id, :name, :email, :phone, :subject, :message, :preferred_branch, :preferred_service, 'new', :ip_hash)`,
      {
        id: crypto.randomUUID(),
        name,
        email,
        phone: clip(body.phone, MAX.short),
        subject: clip(body.subject, MAX.short),
        message,
        preferred_branch: clip(body.preferred_branch, MAX.short),
        preferred_service: clip(body.preferred_service, MAX.short),
        ip_hash: hashIp(req),
      },
    );

    res.status(201).json({ success: true });
  } catch (error) { next(error); }
});

// ---------------------------------------------------------------------------
// Website lead -> Odoo CRM
// ---------------------------------------------------------------------------
// Every public form posts a copy here so sales see it in the CRM. This is a
// SIDE CHANNEL: the authoritative record is already in MySQL via /bookings or
// /contact, so a failure here loses a CRM card, never the enquiry itself.

const leadLimiter = rateLimit({
  windowMs: 10 * 60 * 1000,
  limit: 5,
  standardHeaders: true,
  legacyHeaders: false,
});

const escapeHtml = (value) =>
  String(value).replace(/[&<>"']/g, (char) =>
    ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char]);

// Odoo's description is an HTML field, so the submitted text is escaped rather
// than stripped — a patient called "Marie & Co" keeps their name.
function describeLead(body) {
  return [
    ['Form', clip(body.formType ?? body.source, 60)],
    ['Page', clip(body.url, 300)],
    ['Email', clip(body.email, 120)],
    ['Birthday', clip(body.birthday, 20)],
    ['Preferred branch', clip(body.branch, 80)],
    ['Topic', clip(body.topic, 120)],
    ['Preferred doctor', clip(body.doctor, 80)],
    ['Interested treatment', clip(body.treatment, 160)],
    ['Message', clip(body.message, 1500)],
  ]
    .filter(([, value]) => value)
    .map(([label, value]) => `<p><b>${escapeHtml(label)}:</b> ${escapeHtml(value)}</p>`)
    .join('');
}

leadsRouter.post('/lead', leadLimiter, async (req, res) => {
  if (!odooConfigured()) {
    // Not an error the visitor caused, and not one they can act on.
    return res.status(503).json({ ok: false, error: 'CRM is not configured' });
  }

  const body = req.body ?? {};
  const name = clip(body.name, 120)?.trim();
  const phone = clip(body.phone, 30)?.replace(/[^\d+]/g, '') ?? '';

  if (!name || phone.replace(/\D/g, '').length < 8) {
    return res.status(400).json({ ok: false, error: 'A name and a valid phone number are required' });
  }

  try {
    const values = {
      name: `Website - ${name}`,
      contact_name: name,
      phone,
      email_from: clip(body.email, 120) || false,
      source_id: await websiteSource(),
      description: describeLead(body),
    };
    if (config.odoo.leadUserId) values.user_id = config.odoo.leadUserId;
    if (config.odoo.leadTeamId) values.team_id = config.odoo.leadTeamId;

    const id = await odooKw('crm.lead', 'create', [values]);
    console.log(`[api] website lead -> odoo crm.lead ${id}`);
    return res.json({ ok: true });
  } catch (error) {
    // A stale uid is the usual cause; drop it so the next lead re-authenticates.
    resetOdooSession();
    console.error(`[api] website lead to Odoo failed: ${error.message}`);
    return res.status(502).json({ ok: false, error: 'CRM is unavailable' });
  }
});
