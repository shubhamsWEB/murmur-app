// The sign-in email: the code large and alone on its line, what it's for, how long it works, and what to do if you
// didn't ask for it. A plain-text part for every mail app, and simple HTML (tables and inline styles, which every
// client renders, dark mode included) for the rest. Nothing in it links anywhere but usemurmur.live.

const escape = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);

export function signInEmail(code, { minutes = 10 } = {}) {
  const spaced = `${code.slice(0, 3)} ${code.slice(3)}`;
  const subject = `${code} is your Murmur sign-in code`;
  const text = [
    "Sign in to Murmur Cloud",
    "",
    `Your code: ${spaced}`,
    "",
    `Enter it in Murmur to finish signing in. It works for ${minutes} minutes and only once.`,
    "",
    "If you didn't ask for this code, you can ignore this email: nobody can sign in without it.",
    "",
    "Murmur Cloud handles only your dictation and commands. Your files, search index, memory and meetings stay on",
    "your computer.",
    "",
    "Murmur · https://usemurmur.live",
  ].join("\n");
  const html = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light dark"><meta name="supported-color-schemes" content="light dark">
<title>${escape(subject)}</title></head>
<body style="margin:0;padding:0;background:#f6f1ea;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Helvetica,Arial,sans-serif;color:#221e1c;">
<div style="display:none;max-height:0;overflow:hidden;">Your Murmur sign-in code is ${escape(spaced)}. It works for ${minutes} minutes.</div>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f6f1ea;padding:32px 16px;">
<tr><td align="center">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:480px;background:#ffffff;border:1px solid #e6ddd2;border-radius:14px;">
<tr><td style="padding:32px 32px 8px;">
<p style="margin:0 0 4px;font-size:15px;font-weight:600;color:#221e1c;">Murmur</p>
<h1 style="margin:0 0 16px;font-size:22px;line-height:1.3;font-weight:650;color:#221e1c;">Sign in to Murmur Cloud</h1>
<p style="margin:0 0 20px;font-size:15px;line-height:1.55;color:#4a433e;">Enter this code in Murmur to finish signing in.</p>
</td></tr>
<tr><td style="padding:0 32px;">
<div style="font-size:34px;line-height:1;letter-spacing:6px;font-weight:700;font-family:'SF Mono',Menlo,Consolas,monospace;background:#f6f1ea;border-radius:10px;padding:18px 0;text-align:center;color:#221e1c;">${escape(spaced)}</div>
</td></tr>
<tr><td style="padding:20px 32px 28px;">
<p style="margin:0 0 12px;font-size:14px;line-height:1.55;color:#4a433e;">It works for ${minutes} minutes and only once. If you didn't ask for it, ignore this email: nobody can sign in without the code.</p>
<p style="margin:0;font-size:13px;line-height:1.55;color:#7a716a;">Murmur Cloud handles only your dictation and commands. Your files, search index, memory and meetings stay on your computer.</p>
</td></tr>
</table>
<p style="margin:16px 0 0;font-size:12px;color:#8a8178;"><a href="https://usemurmur.live" style="color:#8a8178;">usemurmur.live</a></p>
</td></tr></table>
</body></html>`;
  return { subject, text, html };
}
