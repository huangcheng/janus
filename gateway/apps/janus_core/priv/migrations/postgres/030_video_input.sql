-- Video input (v0.4): a binding-level capability flag.
--
-- `video_url` on the chat face is passed through byte-identical to the
-- provider, so whether a request CAN be served is a property of the
-- LEG, not the public name: a combined model may bind one provider that
-- understands video and one that does not (qwen4-max = dashscope +
-- voyah). Route selection keeps only flagged legs for a video-carrying
-- request and fails closed with a distinct 400 when none is flagged.
-- Default 0: nothing is assumed video-capable until an operator flags it.
ALTER TABLE model_routes ADD COLUMN IF NOT EXISTS video_input SMALLINT NOT NULL DEFAULT 0;
