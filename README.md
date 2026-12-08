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

## Speaking questions (🎤)

Teachers can choose **Speaking 🎤** as a question type. The pupil hears the word or sentence (the teacher's own recording or the Azure Malay voice), taps 🎤, and says it.
The `pronounce` Edge Function scores it with Azure pronunciation assessment and saves the answer (`supabase/10_speaking.sql`). The score is 0-100, and the teacher sets the pass mark per question (default 60).
Teacher recordings are stored in the public `speak` storage bucket. Pupils' recordings go to the private `speak-rec` bucket; teachers play them from result sheets (▶ Listen), and they are deleted after 30 days.
