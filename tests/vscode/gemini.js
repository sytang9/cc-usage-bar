// VS Code sidebar tests: the read-only Gemini row (the Codex row's rules; codex.js covers those in full).
'use strict';
const { assert, fs, path, ACC, now, check, run, e, acct, capOf, opts, panel, ui, rowOf } = require('./harness');

run(async () => {
    const CACHE = path.join(ACC, '.gemini-usage-cache');

    await check('gemini: the sidebar reads ccswitch\'s cache; no cache -> no row; never a target or a saved account', () => {
        assert.ok(!e.readAccounts().accounts.some((a) => a.provider === 'gemini'));
        fs.writeFileSync(CACHE, JSON.stringify({ fetched_at: now - 60, five_hour_pct: 0, seven_day_pct: 1, five_hour_reset_epoch: null, seven_day_reset_epoch: now + 86400 }));
        try {
            const { accounts, cap } = e.readAccounts();
            assert.deepStrictEqual(accounts[accounts.length - 1], { label: 'gemini', provider: 'gemini', state: 'ok', fetched_at: now - 60, five_pct: 0, week_pct: 1,
                five_reset_epoch: null, week_reset_epoch: now + 86400, email: null });
            assert.ok(!('gemini' in cap.loads) && !cap.ranked.includes('gemini') && !cap.saved.includes('gemini'));
        } finally { fs.rmSync(CACHE); }
    });

    await check('gemini: named in its tooltip and details, lock icon, no actions; Codex keeps its own name', () => {
        const ro = (p, five) => acct(p, five, 5, now - 60, { provider: p, email: null });
        const a = [acct('002', 23, 64, now - 60), ro('codex', 1), ro('gemini', 2), ro('toString', 3)];
        const d = e.panelData(a, capOf(a, '002', [], ['002']), opts);
        assert.deepStrictEqual(d.rows.map((r) => r.source), [null, 'Codex', 'Gemini', 'Other']);
        assert.deepStrictEqual([d.rows[2].icon, d.rows[2].tip, d.rows[2].actions], ['readonly', 'Gemini (read-only)', []]);
        const html = panel().render(d, ui({ openRow: 'gemini' }));
        assert.ok(rowOf(html, 'gemini').includes('title="Gemini (read-only)"') && rowOf(html, 'codex').includes('title="Codex (read-only)"'));
        assert.ok(html.includes('Gemini usage, never a switch target') && !html.includes('Codex usage, never'));
    });
});
