# QuizBeat

Game-style practice quizzes for SJKC Yeong Seng: teacher dashboard + student play, backed by Supabase.

The page uses the public anon key; all data access goes through database functions that check the logged-in user.

## Phase 2 prototype: pronunciation check (`pronounce.html`)

`pronounce.html` lets you type a Malay word or sentence, hear it (Azure Malay voice), record yourself, and get a pronunciation score.
It calls the Supabase Edge Function `supabase/functions/pronounce`, which sends the recording to Azure Speech pronunciation assessment (`ms-MY`).

Setup once:
1. In the Azure portal create a **Speech** resource (Free F0 tier, region Southeast Asia). Copy **Key 1** and the **Region**.
2. In Supabase > Edge Functions > Secrets add `AZURE_SPEECH_KEY` (Key 1) and `AZURE_SPEECH_REGION` (e.g. `southeastasia`).
3. Open `pronounce.html` from the same site as the app (it reuses the app login) or log in on the page.
