-- mpv Whisper Subtitles Advanced Script
-- Integrates with the WhisperSubs Python project for transcription
--
-- Features:
--   - Uses whisper_subs.py for full compatibility with the project
--   - Supports multiple models and providers (local, Groq, OpenAI, etc.)
--   - Automatic furigana/pinyin generation for Japanese/Chinese
--   - Segment transcription (A-B loop)
--   - Progress tracking

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

local opts = {
    -- Path to whisper_subs.py
    whisper_subs_path = "~/repos/.whisper-subs/whisper_subs.py",
    -- Default model
    model = "base",
    -- Language
    language = "",
    -- Provider prefix (e.g., "groq:", "openai:", or empty for local)
    provider = "",
    -- Device
    device = "cpu",
    -- Compute type
    compute_type = "int8",
    -- VAD filter
    vad_filter = true,
    -- Output directory
    output_dir = "",
    -- Generate furigana/pinyin
    furigana = false,
    furigana_mode = "furigana", -- furigana or pinyin
    furigana_method = "brackets", -- ruby or brackets
    -- Show progress
    show_progress = true,
}

-- Model cycle list
local models = {"tiny", "base", "small", "medium", "large", "large-v2", "large-v3"}

local function cycle_model(direction)
    local current = opts.model
    local idx = 1
    for i, m in ipairs(models) do
        if m == current then
            idx = i
            break
        end
    end
    if direction > 0 then
        idx = idx + 1
        if idx > #models then idx = 1 end
    else
        idx = idx - 1
        if idx < 1 then idx = #models end
    end
    opts.model = models[idx]
    show_osd("Whisper model: " .. opts.model, 2)
    msg.info("Whisper model changed to: " .. opts.model)
end

(require 'mp.options').read_options(opts, "whisper_subs_advanced")

local transcribe_state = {
    active = false,
    job_id = 0,
    audio_file = "",
    srt_file = "",
    process = nil,
    start_time = 0,
    end_time = 0,
    is_segment = false,
    timer = nil,
}

local function expand_path(path)
    if path:sub(1, 1) == "~" then
        return os.getenv("HOME") .. path:sub(2)
    end
    return path
end

local function get_output_dir()
    if opts.output_dir ~= "" then
        return expand_path(opts.output_dir)
    end
    local cwd = mp.get_property("working-directory")
    if cwd then return cwd end
    return "."
end

local function get_media_filename()
    local path = mp.get_property("path")
    if not path then return nil end
    local filename = path:match("([^/\\]+)%.%w+$")
    return filename or "video"
end

local function show_osd(text, duration)
    if opts.show_progress then
        mp.osd_message(text, duration or 3)
    end
    msg.info(text)
end

local function cleanup_temp_files()
    if transcribe_state.audio_file ~= "" and utils.file_exists(transcribe_state.audio_file) then
        os.remove(transcribe_state.audio_file)
    end
end

local function extract_audio_segment(callback)
    local path = mp.get_property("path")
    if not path then
        show_osd("Error: No media loaded")
        callback(false, "No media loaded")
        return
    end

    local filename = get_media_filename()
    local output_dir = get_output_dir()
    local timestamp = os.date("%Y%m%d_%H%M%S")
    local audio_file = utils.join_path(output_dir, filename .. "_" .. timestamp .. ".wav")

    transcribe_state.audio_file = audio_file

    local args = {"ffmpeg", "-y", "-i", path}

    if transcribe_state.is_segment then
        local a = mp.get_property_number("ab-loop-a")
        local b = mp.get_property_number("ab-loop-b")
        if a and b and a > 0 and b > a then
            table.insert(args, "-ss")
            table.insert(args, string.format("%.3f", a))
            table.insert(args, "-to")
            table.insert(args, string.format("%.3f", b))
            transcribe_state.start_time = a
            transcribe_state.end_time = b
        else
            show_osd("Error: No valid A-B loop set")
            callback(false, "No valid A-B loop")
            return
        end
    end

    table.insert(args, "-vn")
    table.insert(args, "-acodec")
    table.insert(args, "pcm_s16le")
    table.insert(args, "-ar")
    table.insert(args, "16000")
    table.insert(args, "-ac")
    table.insert(args, "1")
    table.insert(args, audio_file)

    show_osd("Extracting audio...")
    msg.info("Extracting audio: " .. table.concat(args, " "))

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        args = args,
    }, function(success, result)
        if success and result.status == 0 then
            show_osd("Audio extracted, starting transcription...")
            callback(true)
        else
            local err = result.error_string or "ffmpeg failed"
            show_osd("Audio extraction failed: " .. err)
            callback(false, err)
        end
    end)
end

local function build_whisper_args(audio_file, output_dir)
    local script_path = expand_path(opts.whisper_subs_path)
    local model = opts.model
    if opts.provider ~= "" then
        model = opts.provider .. model
    end

    local args = {
        "python3", script_path,
        model,
        "--file", audio_file,
    }

    -- Add output directory if specified
    if output_dir ~= "" then
        -- whisper_subs.py uses --file for local files
        -- The output goes to the configured OUTPUT_DIR
    end

    return args
end

local function run_whisper_transcription()
    local audio_file = transcribe_state.audio_file
    local output_dir = get_output_dir()
    local args = build_whisper_args(audio_file, output_dir)

    msg.info("Running WhisperSubs: " .. table.concat(args, " "))

    local start_time = mp.get_time()
    transcribe_state.process = mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        args = args,
    }, function(success, result)
        local elapsed = mp.get_time() - start_time
        if success and result.status == 0 then
            show_osd(string.format("Transcription complete (%.1fs)", elapsed), 5)
            find_and_load_srt()
        else
            local err = result.error_string or "Transcription failed"
            show_osd("Transcription failed: " .. err, 5)
            msg.error("Transcription failed: " .. err)
        end
        cleanup_transcribe_state()
    end)

    -- Progress timer
    transcribe_state.timer = mp.add_periodic_timer(2, function()
        if transcribe_state.process then
            local elapsed = mp.get_time() - start_time
            show_osd(string.format("Transcribing... %.1fs (model: %s)", elapsed, opts.model))
        else
            if transcribe_state.timer then
                transcribe_state.timer:kill()
                transcribe_state.timer = nil
            end
        end
    end)
end

local function find_and_load_srt()
    local filename = get_media_filename()
    local output_dir = get_output_dir()
    local files = utils.readdir(output_dir, "files")
    local latest_srt = nil
    local latest_time = 0

    if files then
        for _, f in ipairs(files) do
            if f:match("%.srt$") and f:find(filename, 1, true) then
                local filepath = utils.join_path(output_dir, f)
                local info = utils.file_info(filepath)
                if info and info.mtime > latest_time then
                    latest_time = info.mtime
                    latest_srt = filepath
                end
            end
        end
    end

    if latest_srt and utils.file_exists(latest_srt) then
        -- Apply furigana if enabled
        if opts.furigana then
            apply_furigana(latest_srt)
        else
            load_subtitle(latest_srt)
        end
    else
        show_osd("Error: Subtitle file not found", 5)
        msg.error("Subtitle file not found for: " .. filename)
    end
end

local function apply_furigana(srt_file)
    -- Use the furigana filter from whisper_subs
    local script_path = expand_path(opts.whisper_subs_path):gsub("whisper_subs%.py$", "")
    local furigana_script = script_path .. "scripts/furigana.py"

    if not utils.file_exists(furigana_script) then
        msg.warn("Furigana script not found, loading original SRT")
        load_subtitle(srt_file)
        return
    end

    local args = {
        "python3", furigana_script,
        "--input", srt_file,
        "--mode", opts.furigana_mode,
        "--method", opts.furigana_method,
    }

    msg.info("Applying furigana: " .. table.concat(args, " "))

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        args = args,
    }, function(success, result)
        if success and result.status == 0 then
            -- Load the modified SRT
            local furigana_srt = srt_file:gsub("%.srt$", "_furigana.srt")
            if utils.file_exists(furigana_srt) then
                load_subtitle(furigana_srt)
            else
                load_subtitle(srt_file)
            end
        else
            msg.warn("Furigana generation failed, loading original SRT")
            load_subtitle(srt_file)
        end
    end)
end

local function load_subtitle(srt_file)
    mp.commandv("sub-add", srt_file)
    show_osd("Loaded subtitles: " .. srt_file, 5)
    msg.info("Loaded subtitles: " .. srt_file)
end

local function cleanup_transcribe_state()
    if transcribe_state.timer then
        transcribe_state.timer:kill()
        transcribe_state.timer = nil
    end
    transcribe_state.active = false
    transcribe_state.process = nil
    transcribe_state.is_segment = false
    transcribe_state.start_time = 0
    transcribe_state.end_time = 0
end

local function start_transcription(is_segment)
    if transcribe_state.active then
        show_osd("Transcription already in progress")
        return
    end

    transcribe_state.active = true
    transcribe_state.is_segment = is_segment
    transcribe_state.job_id = transcribe_state.job_id + 1

    extract_audio_segment(function(success, err)
        if success then
            run_whisper_transcription()
        else
            cleanup_transcribe_state()
        end
    end)
end

local function cancel_transcription()
    if transcribe_state.process then
        mp.commandv("subprocess", "kill", transcribe_state.process)
        transcribe_state.process = nil
    end
    cleanup_transcribe_state()
    cleanup_temp_files()
    show_osd("Transcription cancelled")
end

-- Key bindings
mp.add_key_binding("w", "whisper-transcribe", function()
    start_transcription(false)
end)

mp.add_key_binding("W", "whisper-transcribe-segment", function()
    start_transcription(true)
end)

mp.add_key_binding("ctrl+w", "whisper-cancel", cancel_transcription)

mp.add_key_binding("M", "whisper-cycle-model-next", function()
    cycle_model(1)
end)

mp.add_key_binding("Shift+M", "whisper-cycle-model-prev", function()
    cycle_model(-1)
end)

-- Menu entries
mp.register_script_message("whisper-menu", function()
    mp.commandv("script-message-to", "console", "show-text", "Whisper Subs Menu:\nw - Transcribe full video\nW - Transcribe segment (A-B loop)\nctrl+w - Cancel")
end)

msg.info("WhisperSubs Advanced loaded. Press 'w' to transcribe, 'W' for segment, 'ctrl+w' to cancel.")