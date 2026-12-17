// VS Code sidebar tests: the Fable model's own weekly limit - shown per account, and its off-by-default auto-switch percent.
'use strict';
const {
    assert, fs, path, ACC, now, check, run, cfg, said, usageReply, usageDoc, load, e, memento, calls, acct, capOf, opts, panel, ui, rowOf,
} = require('./harness');

const F = (label, five, week, fable, extra = {}) => acct(label, five, week, now - 60, { fable_pct: fable, fable_reset_epoch: now + 2 * 86400, ...extra });
const ctx = (at) => ({ you: 'me', isSaved: () => true, relogin: new Set(), now, at });
const target = (accounts, at) => { const c = e.capacity({ accounts }, ctx(at)); return [e.autoTarget(c, at), c.autoNext, c.best && c.best.label]; };
const ON = { five: 100, week: 100, fable: 95 };

run(async () => {
    await check('Fable: readSnapshot reads it from the cache; an older cache gives null', () => {
        const cache = path.join(ACC, 'personal', '.usage-cache'), was = fs.readFileSync(cache, 'utf8');
        const of = (l) => e.readSnapshot().accounts.find((a) => a.label === l);
        try {
            fs.writeFileSync(cache, JSON.stringify({ ...JSON.parse(was), fable_pct: 57, fable_reset_epoch: now + 60 }));
            assert.deepStrictEqual([of('personal').fable_pct, of('personal').fable_reset_epoch], [57, now + 60]);
            assert.deepStrictEqual([of('work').fable_pct, of('work').fable_reset_epoch], [null, null]);
        } finally { fs.writeFileSync(cache, was); }
    });

    await check('Fable: a limit whose reset passed after the fetch shows 0%', () => {
        const r = e.rolled(F('x', 1, 2, 90, { fetched_at: now - 240, fable_reset_epoch: now - 60 }), now);
        assert.deepStrictEqual([r.fable_pct, r.fable_reset_epoch, r.week_pct], [0, null, 2]);
    });

    await check('Fable: shown in Usage, If you run out, the row and its details; hidden for an account without it', () => {
        const a = [F('me', 23, 68, 3), F('b', 20, 52, 56), acct('c', 1, 2, now - 60, { week_reset_epoch: now + 5 * 86400 })];
        const d = e.panelData(a, capOf(a, 'me'), opts);
        assert.deepStrictEqual([d.active.fable, d.next.fable, d.rows[2].fable], [3, 56, null]);
        const html = panel().render(d, ui({ openRow: 'b' }));
        assert.match(html, /Fable \(7 day\)<\/span><span class="p">3%/);
        assert.match(html, /Session 20% · Weekly 52% · Fable&nbsp;56%/);
        assert.match(rowOf(html, 'b'), /20% · 52% · Fable 56%/);
        assert.match(html, /Fable \(7 day\)<\/span><span class="v">56% · resets /);
        assert.ok(!/Fable/.test(rowOf(html, 'c')));
        assert.ok(!/Fable/.test(panel().render(e.panelData(a, capOf(a, 'c'), opts), ui()).split('If you run out')[0]), 'no Fable bar for c');
        assert.match(e.statusTooltip(capOf(a, 'me'), a, false).value, /Fable 3%/);
        assert.ok(!/Fable/.test(e.statusTooltip(capOf(a, 'c'), a, false).value));
    });

    await check('Fable percent off (default): a full Fable limit never switches, and never blocks a target', () => {
        assert.strictEqual(e.FULL.fable, 0);
        assert.deepStrictEqual(target([F('me', 10, 20, 100), F('b', 5, 5, 0)], e.FULL), [null, 'b', 'b']);
        assert.deepStrictEqual(target([F('me', 100, 20, 1), F('b', 5, 5, 100)], e.FULL), ['b', 'b', 'b']);
    });

    await check('Fable percent on: switches at it, only to an account with room in all three limits', () => {
        const me = F('me', 10, 20, 95);
        assert.strictEqual(e.overAt({ five: 10, week: 20, fable: 95 }, ON), 'fable');
        assert.deepStrictEqual(target([me, F('b', 5, 5, 96), F('c', 5, 5, 94, { week_reset_epoch: now + 5 * 86400 })], ON), ['c', 'c', 'c']);
        assert.deepStrictEqual(target([me, F('b', 5, 5, 96), acct('c', 5, 5, now - 60), F('d', 100, 5, 0)], ON).slice(0, 2), [null, null],
            'over, unknown Fable, full 5h: stay');
        assert.deepStrictEqual(target([F('me', 10, 20, 94), F('c', 5, 5, 0)], ON)[0], null, 'under the percent');
    });

    await check('Fable percent on: a full 5h or weekly limit prefers Fable room, but is never stuck without it', () => {
        const me = F('me', 100, 20, 10), b = F('b', 5, 5, 100), c = F('c', 5, 50, 10, { week_reset_epoch: now + 5 * 86400 });
        assert.deepStrictEqual(target([me, b, c], ON), ['c', 'c', 'c'], 'b resets sooner, but has no Fable room');
        assert.deepStrictEqual(target([me, b], ON), ['b', 'b', 'b']);
        assert.strictEqual(target([F('me', 5, 5, 100), F('a', 100, 20, 10)], ON)[0], null, 'on b now: no switch straight back');
    });

    await check('autoSwitchAtFable: end to end, with its toast and label; anything but 50-100 is off', async () => {
        const p = require('../../vscode/package.json').contributes.configuration.properties['claudeUsage.autoSwitchAtFable'];
        assert.deepStrictEqual([p.type, p.default, p.minimum, p.maximum, p.scope], ['integer', 0, 0, 100, 'machine']);
        for (const [v, want] of [[95, 95], [100, 100], [49, 0], [101, 0], ['95', 0], [undefined, 0]]) assert.strictEqual(e.autoPct(v, 0), want, String(v));
        assert.strictEqual(e.autoLabel(ON), 'Auto-switch at 100% · Fable 95%');
        assert.strictEqual(e.autoLabel(e.FULL), 'Auto-switch at 100%');
        const files = ['work', 'personal'].map((l) => path.join(ACC, l, '.usage-cache')), was = files.map((f) => fs.readFileSync(f, 'utf8'));
        const put = (i, over) => fs.writeFileSync(files[i], JSON.stringify({ ...JSON.parse(was[i]), ...over }));
        cfg.autoSwitch = true;
        try {
            put(0, { five_hour_pct: 10, fable_pct: 97, fable_reset_epoch: now + 86400 });
            put(1, { fable_pct: 5, fable_reset_epoch: now + 86400 });
            const w = load();
            usageReply(usageDoc({ work: 'ok', personal: 'ok' }));
            await w.checkLogins();
            const go = () => w.autoSwitch(w.readAccounts().cap, memento(true), () => {});
            assert.strictEqual((await go()).skip, 'no target', 'off by default');
            cfg.autoSwitchAtFable = 95;
            assert.strictEqual((await go()).to, 'personal');
            assert.strictEqual(calls().pop(), 'personal');
            assert.ok(said.some((t) => t.startsWith('Auto-switched Claude Code: work is at 97% (Fable), now on personal')), said.join('|'));
        } finally {
            delete cfg.autoSwitch; delete cfg.autoSwitchAtFable;
            files.forEach((f, i) => fs.writeFileSync(f, was[i]));
        }
    });
});
