import { useEffect, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { X, ArrowRightLeft } from 'lucide-react';
import { api, formatMoney } from '../api';

interface TransferDialogProps {
    open: boolean;
    onClose: () => void;
}

export function TransferDialog({ open, onClose }: TransferDialogProps) {
    const queryClient = useQueryClient();
    const [fromId, setFromId] = useState<number | ''>('');
    const [toId, setToId] = useState<number | ''>('');
    const [amount, setAmount] = useState('');
    const [success, setSuccess] = useState(false);

    const { data: accounts } = useQuery({
        queryKey: ['accounts'],
        queryFn: api.listAccounts,
        enabled: open,
    });

    // Transfers are only supported between deposit accounts
    // (checking, savings, vacation fund) — not credit cards.
    const depositAccounts = (accounts ?? []).filter((a) => a.type !== 'credit');

    const mutation = useMutation({
        mutationFn: api.transfer,
        onSuccess: () => {
            setSuccess(true);
            queryClient.invalidateQueries({ queryKey: ['accounts'] });
            queryClient.invalidateQueries({ queryKey: ['account'] });
            queryClient.invalidateQueries({ queryKey: ['transactions'] });
        },
    });

    useEffect(() => {
        if (open) {
            setFromId('');
            setToId('');
            setAmount('');
            setSuccess(false);
            mutation.reset();
        }
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [open]);

    if (!open) return null;

    const amountCents = Math.round(Number(amount) * 100);
    const fromAccount = depositAccounts.find((a) => a.id === fromId);
    const validAmount = Number.isInteger(amountCents) && amountCents > 0;
    const insufficient =
        fromAccount !== undefined && validAmount && amountCents > fromAccount.balance_cents;
    const canSubmit =
        fromId !== '' && toId !== '' && fromId !== toId && validAmount && !insufficient && !mutation.isPending;

    const handleSubmit = (e: React.FormEvent) => {
        e.preventDefault();
        if (!canSubmit) return;
        mutation.mutate({
            fromAccountId: fromId as number,
            toAccountId: toId as number,
            amountCents,
        });
    };

    return (
        <div
            className="fixed inset-0 z-50 flex items-center justify-center bg-slate-900/50 px-4"
            onClick={onClose}
        >
            <div
                className="w-full max-w-md rounded-2xl bg-white p-6 text-slate-900 shadow-card"
                onClick={(e) => e.stopPropagation()}
                role="dialog"
                aria-modal="true"
                aria-label="Transfer funds"
            >
                <div className="flex items-center justify-between">
                    <h2 className="flex items-center gap-2 text-lg font-semibold text-slate-900">
                        <ArrowRightLeft className="h-5 w-5 text-brand-700" />
                        Transfer funds
                    </h2>
                    <button
                        type="button"
                        onClick={onClose}
                        className="rounded p-1 text-slate-400 hover:bg-slate-100 hover:text-slate-600"
                        aria-label="Close"
                    >
                        <X className="h-5 w-5" />
                    </button>
                </div>

                {success ? (
                    <div className="mt-6 space-y-4">
                        <p className="rounded-lg bg-emerald-50 px-4 py-3 text-sm text-emerald-700">
                            Transfer complete. Balances have been updated.
                        </p>
                        <button
                            type="button"
                            onClick={onClose}
                            className="w-full rounded-lg bg-brand-700 px-4 py-2 text-sm font-medium text-white hover:bg-brand-800"
                        >
                            Done
                        </button>
                    </div>
                ) : (
                    <form onSubmit={handleSubmit} className="mt-6 space-y-4">
                        <div>
                            <label htmlFor="transfer-from" className="block text-sm font-medium text-slate-700">
                                From
                            </label>
                            <select
                                id="transfer-from"
                                value={fromId}
                                onChange={(e) => setFromId(e.target.value === '' ? '' : Number(e.target.value))}
                                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm focus:border-brand-500 focus:outline-none"
                            >
                                <option value="">Select account…</option>
                                {depositAccounts.map((a) => (
                                    <option key={a.id} value={a.id} disabled={a.id === toId}>
                                        {a.name} — {formatMoney(a.balance_cents, a.currency)}
                                    </option>
                                ))}
                            </select>
                        </div>

                        <div>
                            <label htmlFor="transfer-to" className="block text-sm font-medium text-slate-700">
                                To
                            </label>
                            <select
                                id="transfer-to"
                                value={toId}
                                onChange={(e) => setToId(e.target.value === '' ? '' : Number(e.target.value))}
                                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm focus:border-brand-500 focus:outline-none"
                            >
                                <option value="">Select account…</option>
                                {depositAccounts.map((a) => (
                                    <option key={a.id} value={a.id} disabled={a.id === fromId}>
                                        {a.name} — {formatMoney(a.balance_cents, a.currency)}
                                    </option>
                                ))}
                            </select>
                        </div>

                        <div>
                            <label htmlFor="transfer-amount" className="block text-sm font-medium text-slate-700">
                                Amount (USD)
                            </label>
                            <input
                                id="transfer-amount"
                                type="number"
                                min="0.01"
                                step="0.01"
                                inputMode="decimal"
                                placeholder="0.00"
                                value={amount}
                                onChange={(e) => setAmount(e.target.value)}
                                className="mt-1 w-full rounded-lg border border-slate-300 px-3 py-2 text-sm focus:border-brand-500 focus:outline-none"
                            />
                            {insufficient && (
                                <p className="mt-1 text-xs text-rose-600">
                                    Insufficient funds in {fromAccount?.name}.
                                </p>
                            )}
                        </div>

                        {mutation.isError && (
                            <p className="rounded-lg bg-rose-50 px-4 py-3 text-sm text-rose-700">
                                {(mutation.error as Error).message}
                            </p>
                        )}

                        <button
                            type="submit"
                            disabled={!canSubmit}
                            className="w-full rounded-lg bg-brand-700 px-4 py-2 text-sm font-medium text-white hover:bg-brand-800 disabled:cursor-not-allowed disabled:opacity-50"
                        >
                            {mutation.isPending ? 'Transferring…' : 'Transfer'}
                        </button>
                    </form>
                )}
            </div>
        </div>
    );
}
