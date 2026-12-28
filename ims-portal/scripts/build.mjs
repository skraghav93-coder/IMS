// Copies the site to dist/ and writes the public Supabase settings into config.js
import { cpSync, rmSync, writeFileSync } from 'node:fs';
const e = process.env;
const url = (e.SUPABASE_URL || e.NEXT_PUBLIC_SUPABASE_URL || '').replace(/\/+$/, '');
const key = e.SUPABASE_PUBLISHABLE_KEY || e.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY || e.SUPABASE_ANON_KEY || e.NEXT_PUBLIC_SUPABASE_ANON_KEY || '';
const fail = m => { console.error('Build stopped: ' + m); process.exit(1); };
if (!url || !key) fail('set SUPABASE_URL and SUPABASE_PUBLISHABLE_KEY in Vercel, then redeploy.');
let role = '';
try { role = JSON.parse(Buffer.from(key.split('.')[1], 'base64url')).role; } catch { /* new-style key */ }
if (key.startsWith('sb_secret_') || role === 'service_role') fail('this is a SECRET key. Use the publishable key, because every visitor can read it.');
rmSync('dist', { recursive: true, force: true });
cpSync('src', 'dist', { recursive: true });
cpSync('node_modules/@supabase/supabase-js/dist/umd/supabase.js', 'dist/supabase.js');
cpSync('node_modules/exceljs/dist/exceljs.min.js', 'dist/exceljs.js');
writeFileSync('dist/config.js', `window.IMS_CONFIG=${JSON.stringify({ url, key })};\n`);
console.log('Built dist/ for ' + url);
