// Public client settings. The anon key is meant to be public: what each person
// can read or change is decided by the database rules (row level security).
window.APP_CONFIG = {
  // Cloudflare Turnstile site key (public). Needed only if Captcha protection is on in Supabase.
  turnstile: '',
  url: 'https://tafpenozczlolahnkuzm.supabase.co',
  key: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InRhZnBlbm96Y3psb2xhaG5rdXptIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTM5NzQ2ODMsImV4cCI6MjEwOTU1MDY4M30.I2tUaZlFY7k3yAVd5iB__foDv-LefPbsv9sZyk50yss'
};
