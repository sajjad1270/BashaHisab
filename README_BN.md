# BashaHisab Permanent Delete — Implementation Bundle v4 (versioning fail-closed)

এই bundle-এ আছে:

- `supabase/migrations/20270101190000_house_permanent_delete.sql`
- `supabase/functions/delete-household/index.ts`
- `supabase/config.toml`
- `patch_bashahisab_permanent_delete.ps1`

## গুরুত্বপূর্ণ সীমাবদ্ধতা

Cloud Mode-এর deletion irreversible। Edge Function প্রথমে household-কে database-level lock করে এবং একটি ১০ মিনিটের worker lease claim করে। একই job-এ concurrent worker আটকানো হয়; কাজ চললে lease renew হয়। এরপর শুধু ওই household ID-র `bh-receipts` Storage folder থেকে receipt মুছে, শেষে `house_invites`, `house_history` এবং `households`-এর row একই SQL transaction-এ মুছে। HTTP response হারালেও পরের retry completed tombstone দেখে idempotent success দেয়।

Local Mode-এর Delete কেবল এই browser-এর IndexedDB snapshot থেকে household সরায়। এটি Supabase Cloud data মুছে না।

Cloud-এর অন্য device Offline থাকলে তার unsynced local queue server থেকে নির্ভরযোগ্যভাবে শনাক্ত করা যায় না। তাই Delete করার আগে সব সদস্যকে সব device-এ Sync শেষ করতে হবে। UI confirmation-এর পর, Edge Function call-এর ঠিক আগে বর্তমান device-এর pending queue আবার পরীক্ষা করে। UI শুধু বর্তমান browser/device-এর queue পরীক্ষা করতে পারে।

## প্রয়োগের ক্রম

1. Bundle-এর `supabase` folder repository root-এ extract করুন।
2. Supabase SQL Editor-এ migration SQL পুরোটা review করে একবার চালান। এটি existing household delete করে না; শুধু job table, guards, functions ও Storage upload policy যোগ করে।
3. Supabase Edge Function `delete-household` deploy করুন। Supabase CLI দিয়ে project link করা থাকলে:

   ```cmd
   supabase functions deploy delete-household
   ```

4. Edge Function environment-এ `SUPABASE_URL`, `SUPABASE_ANON_KEY` এবং `SUPABASE_SERVICE_ROLE_KEY` থাকতে হবে। এগুলো সাধারণত Supabase-provided Edge Function variables। Service role key কখনো browser code, GitHub বা chat-এ দেবেন না।
5. Migration ও Edge Function সফলভাবে deploy হওয়ার পর repository root-এ PowerShell চালান:

   ```cmd
   powershell -NoProfile -ExecutionPolicy Bypass -File .\patch_bashahisab_permanent_delete.ps1
   ```

6. প্রথমে একটি disposable/test Archived household দিয়ে Cloud Mode end-to-end পরীক্ষা করুন। এরপর Local Mode-এ আলাদা test household দিয়ে পরীক্ষা করুন।

## Safety behavior

- শুধুমাত্র Archived household.
- Cloud Mode-এ `households.admin_id = auth.uid()` server-side যাচাই।
- Household নামের exact match confirmation.
- Household row lock এবং deletion-job lock.
- `commit_house`, invitation updates এবং নতুন receipt uploads deletion চলাকালে blocked.
- Receipt path household UUID folder-এর ভেতরেই সীমাবদ্ধ; অচেনা object path পাওয়া গেলে cleanup থেমে যায়।
- Storage deletion সম্পূর্ণ verify না হলে database rows delete হয় না।
- Worker lease একই job-এ concurrent Edge Function run আটকায়; long cleanup-এ lease renew হয়।
- Retryable failure-এর সময় household ও financial history থাকে; deletion job lock বজায় থাকে।
- Storage cleanup আংশিক সফল হয়ে পরে ব্যর্থ হলে ইতিমধ্যে deleted receipt files ফিরিয়ে আনা যায় না; database records থাকে এবং retry দিয়ে অবশিষ্ট cleanup শেষ করতে হয়।

**এই feature বাস্তবে চালুর আগে test household দিয়ে পরীক্ষা জরুরি।**


## অতিরিক্ত preflight

- Migration-টি `accept_invite` ও `issue_invite` RPC-ও replace করে: archived household-এ নতুন invite বন্ধ থাকে এবং invite acceptance household-first lock order ব্যবহার করে।
- Completed deletion job tombstone থাকলে একই household UUID দিয়ে নতুন household তৈরি করা যাবে না।
- Supabase Storage object versioning `DISABLED` না হলে Edge Function deletion শুরু করবে না। `ENABLED` অবস্থায় `remove()` delete marker তৈরি করে এবং `SUSPENDED` অবস্থাতেও versioned পুরোনো bytes থাকতে পারে। Supabase versioning একবার ENABLED হলে আবার DISABLED করা যায় না—শুধু SUSPENDED করা যায়। তাই `bh-receipts` bucket-এর `versioning_status` অবশ্যই `DISABLED` হতে হবে; অন্যথায় এই bundle দিয়ে Permanent Delete ব্যবহার করবেন না। Edge Function এখন নিজেই `getBucket()` দিয়ে এই status যাচাই করে; status `DISABLED` না হলে, এমনকি অজানা হলেও, deletion job শুরু করে না।
- Migration চালানোর আগে SQL Editor-এ সম্পূর্ণ SQL review করুন। এটি existing household বা receipt delete করে না, তবে invite RPC ও receipt upload policy update করে।

- Completed deletion job-এ household-এর নাম `[deleted]` দিয়ে প্রতিস্থাপন করা হয়। Audit tombstone-এ household UUID, requesting Admin UUID, সময় ও receipt count থাকে; financial snapshot বা member list রাখা হয় না।
