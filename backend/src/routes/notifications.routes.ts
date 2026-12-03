/** Notifications and support tickets (customer side). */
import { Router } from 'express';
import { z } from 'zod';
import { requireCustomerAuth, subjectUserId, rejectIfTakeover } from '../middleware/auth';
import { validate } from '../middleware/validate';
import { supportLimiter } from '../middleware/rateLimit';
import { getUserClient, getServiceClient } from '../services/supabase.service';
import { markRead } from '../services/notifications.service';
import { notifyAdminsByEmail } from '../services/admin-gmail.service';
import { parsePagination, pageMeta } from '../utils/pagination';
import { badRequest, ok } from '../utils/httpError';
import { env } from '../config/env';
import { sendEmail } from '../services/resend.service';

export const notificationsRouter = Router();
export const supportRouter = Router();
export const publicContactRouter = Router();

const publicContactSchema = z.object({
  name: z.string().trim().min(1).max(120),
  email: z.string().trim().email().max(160),
  topic: z.enum(['General question', 'Accounts and currencies', 'Deposits', 'Security', 'Partnerships']),
  message: z.string().trim().min(1).max(4000),
}).strict();

function escapeContactHtml(value: string): string {
  return value.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/\"/g, '&quot;').replace(/'/g, '&#39;');
}

publicContactRouter.post('/contact', supportLimiter, validate(publicContactSchema), async (req, res, next) => {
  try {
    const { name, email, topic, message } = req.body as z.infer<typeof publicContactSchema>;
    const safeName = escapeContactHtml(name);
    const safeEmail = escapeContactHtml(email);
    const safeTopic = escapeContactHtml(topic);
    const safeMessage = escapeContactHtml(message).replace(/\r?\n/g, '<br>');
    const sent = await sendEmail({
      to: env.contactEmail,
      subject: `Website enquiry: ${topic}`,
      html: `<h2>New website enquiry</h2><p><strong>Name:</strong> ${safeName}</p><p><strong>Reply email:</strong> ${safeEmail}</p><p><strong>Topic:</strong> ${safeTopic}</p><p><strong>Message:</strong><br>${safeMessage}</p>`,
      text: `New website enquiry\nName: ${name}\nReply email: ${email}\nTopic: ${topic}\n\nMessage:\n${message}`,
      replyTo: email,
      tags: [{ name: 'category', value: 'public_contact' }],
    });
    if (!sent.ok) {
      res.status(503).json({ success: false, message: 'We could not send your message right now. Please call or message us instead.' });
      return;
    }
    res.status(200).json({ success: true, message: 'Your message has been sent successfully.' });
  } catch (err) { next(err); }
});

notificationsRouter.use('/notifications', requireCustomerAuth);

notificationsRouter.get('/notifications', async (req, res, next) => {
  try {
    const p = parsePagination(req.query as Record<string, unknown>);
    const db = req.takeover ? getServiceClient() : getUserClient(req.auth!.supabaseJwt);
    const [list, unread] = await Promise.all([
      db.from('notifications').select('*', { count: 'exact' })
        .eq('profile_id', subjectUserId(req))
        .order('created_at', { ascending: false })
        .range(p.offset, p.offset + p.pageSize - 1),
      db.from('notifications').select('id', { count: 'exact', head: true })
        .eq('profile_id', subjectUserId(req)).is('read_at', null),
    ]);
    if (list.error) throw new Error(list.error.message);
    ok(res, list.data ?? [], 'Notifications', { ...pageMeta(p, list.count ?? 0), unread: unread.count ?? 0 });
  } catch (err) { next(err); }
});

notificationsRouter.post('/notifications/:id/read', async (req, res, next) => {
  try {
    const id = String(req.params.id);
    if (id !== 'all' && !/^[0-9a-f-]{36}$/i.test(id)) throw badRequest('Invalid notification id.');
    await markRead(subjectUserId(req), id);
    ok(res, { id }, 'Marked read');
  } catch (err) { next(err); }
});

supportRouter.use('/support', requireCustomerAuth);

supportRouter.get('/support/tickets', async (req, res, next) => {
  try {
    const db = req.takeover ? getServiceClient() : getUserClient(req.auth!.supabaseJwt);
    const { data, error } = await db
      .from('support_tickets')
      .select('*, support_messages(*)')
      .eq('profile_id', subjectUserId(req))
      .order('updated_at', { ascending: false });
    if (error) throw new Error(error.message);
    ok(res, data ?? [], 'Support tickets');
  } catch (err) { next(err); }
});

const ticketSchema = z.object({
  subject: z.string().min(4).max(120),
  category: z.enum(['general', 'deposits', 'currencies', 'security', 'account']),
  message: z.string().min(10).max(4000),
}).strict();

supportRouter.post('/support/tickets', rejectIfTakeover('takeover.block.support_create'), supportLimiter, validate(ticketSchema), async (req, res, next) => {
  try {
    const db = getServiceClient();
    const { data: ticket, error } = await db
      .from('support_tickets')
      .insert({
        profile_id: subjectUserId(req),
        subject: req.body.subject,
        category: req.body.category,
      })
      .select('*')
      .single();
    if (error) throw new Error(error.message);
    const { error: msgErr } = await db
      .from('support_messages')
      .insert({ ticket_id: ticket.id, sender: 'customer', body: req.body.message });
    if (msgErr) throw new Error(msgErr.message);
    await notifyAdminsByEmail({
      eventType: 'support.ticket_created', subject: 'New customer support request — ' + req.body.subject,
      body: 'A customer submitted a support request requiring administrator attention.\n\nTicket ID: ' + ticket.id +
        '\nCategory: ' + req.body.category + '\nSubject: ' + req.body.subject +
        '\n\nMessage:\n' + String(req.body.message).slice(0, 1500) +
        '\n\nSign in to Meridian and open Support to respond.',
    });
    res.status(201);
    res.json({ success: true, message: 'Support ticket created', data: ticket, meta: {} });
  } catch (err) { next(err); }
});
