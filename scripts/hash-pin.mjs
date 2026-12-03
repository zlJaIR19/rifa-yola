#!/usr/bin/env node
// Generate a bcrypt hash for a PIN.
//   Login PIN (APP_PIN_HASH, 4 digits):          npm run hash-pin -- 1111
//   Admin PIN (ADMIN_PIN_HASH, 4 to 8 digits):   npm run hash-pin -- 482915 --admin
// The admin PIN adds numbers to the raffle. It must be different from the login PIN.
import bcrypt from "bcryptjs";

const args = process.argv.slice(2);
const admin = args.includes("--admin");
const pin = args.find((a) => a !== "--admin");
const varName = admin ? "ADMIN_PIN_HASH" : "APP_PIN_HASH";
const pattern = admin ? /^\d{4,8}$/ : /^\d{4}$/;

if (!pin || !pattern.test(pin)) {
  console.error("Usage: npm run hash-pin -- <4-digit PIN>");
  console.error("       npm run hash-pin -- <4 to 8 digit admin PIN> --admin");
  process.exit(1);
}

const hash = bcrypt.hashSync(pin, 12);
console.log(`\n${varName}: raw hash (paste this into Vercel > Settings > Environment Variables):\n`);
console.log(hash);
console.log("\nLine for .env.local (\"$\" escaped so Next.js does not expand it):\n");
console.log(`${varName}=${hash.replace(/\$/g, "\\$")}`);
console.log();
