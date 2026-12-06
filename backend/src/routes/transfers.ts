import { Router } from 'express';
import { pool } from '../db.js';

export const transfersRouter = Router();

transfersRouter.post('/transfers', async (req, res, next) => {
    const { fromAccountId, toAccountId, amountCents } = req.body ?? {};

    if (!Number.isInteger(fromAccountId) || !Number.isInteger(toAccountId)) {
        return res.status(400).json({ error: 'invalid account id' });
    }
    if (fromAccountId === toAccountId) {
        return res.status(400).json({ error: 'cannot transfer to the same account' });
    }
    if (!Number.isInteger(amountCents) || amountCents <= 0) {
        return res.status(400).json({ error: 'amount must be a positive integer of cents' });
    }

    const client = await pool.connect();
    try {
        await client.query('BEGIN');

        // Lock both rows in a consistent order (by id) to avoid deadlocks.
        const { rows } = await client.query(
            `SELECT id, name, type, balance_cents
             FROM accounts
             WHERE id = ANY($1::int[])
             ORDER BY id
             FOR UPDATE`,
            [[fromAccountId, toAccountId]]
        );

        const from = rows.find((r) => r.id === fromAccountId);
        const to = rows.find((r) => r.id === toAccountId);
        if (!from || !to) {
            await client.query('ROLLBACK');
            return res.status(404).json({ error: 'account not found' });
        }
        if (from.type === 'credit' || to.type === 'credit') {
            await client.query('ROLLBACK');
            return res.status(400).json({ error: 'transfers are only supported between deposit accounts' });
        }
        if (from.balance_cents < amountCents) {
            await client.query('ROLLBACK');
            return res.status(400).json({ error: 'insufficient funds' });
        }

        await client.query(
            `UPDATE accounts SET balance_cents = balance_cents - $1 WHERE id = $2`,
            [amountCents, fromAccountId]
        );
        await client.query(
            `UPDATE accounts SET balance_cents = balance_cents + $1 WHERE id = $2`,
            [amountCents, toAccountId]
        );
        await client.query(
            `INSERT INTO transactions (account_id, posted_at, description, merchant, category, amount_cents)
             VALUES ($1, NOW(), $2, 'Internal Transfer', 'Transfer', $3),
                    ($4, NOW(), $5, 'Internal Transfer', 'Transfer', $6)`,
            [
                fromAccountId,
                `Transfer to ${to.name}`,
                -amountCents,
                toAccountId,
                `Transfer from ${from.name}`,
                amountCents,
            ]
        );

        const { rows: updated } = await client.query(
            `SELECT id, name, type, account_number, balance_cents, currency, opened_at
             FROM accounts
             WHERE id = ANY($1::int[])
             ORDER BY id`,
            [[fromAccountId, toAccountId]]
        );

        await client.query('COMMIT');
        res.status(201).json({ accounts: updated });
    } catch (err) {
        await client.query('ROLLBACK').catch(() => undefined);
        next(err);
    } finally {
        client.release();
    }
});
