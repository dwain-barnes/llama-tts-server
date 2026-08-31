#include "arg.h"
#include "common.h"
#include "sampling.h"
#include "log.h"
#include "llama.h"
#include "mtmd.h"
#include "mtmd-helper.h"

#include <cpp-httplib/httplib.h>
#include <nlohmann/json.hpp>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <map>
#include <mutex>
#include <string>
#include <vector>

/**
 * Please note that this is NOT a production-ready binary.
 * It keeps one model resident and serves it over HTTP, so a caller does not pay
 * the load cost per utterance like llama-tts does.
 * For contributors: please keep this code simple and easy to understand.
 */

using json = nlohmann::ordered_json;

static const size_t TTS_MAX_INPUT = 4096;

// Fallback only. libmtmd does not expose the frame rate, so the first completed
// request measures it (n_samples / sample_rate / n_frames) and every later
// request uses the measured value. 12.5 fps matches the Pocket TTS pipeline's
// own internal constant and is close enough for the first request's budget.
static const double TTS_DEFAULT_FPS = 12.5;

// Upper bound on an uploaded reference clip, before base64 (30 s of 48 kHz
// stereo float WAV with room to spare). Anything larger is not a voice sample.
static const size_t TTS_MAX_VOICE_BYTES = 16 * 1024 * 1024;

static const double TTS_VOICE_MIN_SECONDS = 3.0;
static const double TTS_VOICE_MAX_SECONDS = 30.0;

/**
 * One selectable voice.
 *
 * Voice cloning here is not a per-voice model: it is the same weights with a
 * different reference waveform, and libmtmd derives the speaker conditioning
 * from that waveform inside every generation. It never hands the derived
 * embedding back, so there is nothing to cache on that side. What is worth
 * keeping is the decoded clip: mtmd_helper_bitmap_init_from_file() reads the
 * file, decodes it and resamples it, which is the part that would otherwise be
 * repaid on every request. So the bitmap is loaded on first use and then
 * reused, and switching voices costs a map lookup.
 */
struct tts_voice {
    std::string      name;
    std::string      path;
    mtmd::bitmap_ptr bitmap; // loaded lazily, then held for the process lifetime
};

struct tts_server {
    llama_context     * lctx  = nullptr;
    mtmd_context      * mctx  = nullptr;
    common_sampler    * smpl  = nullptr;
    const llama_vocab * vocab = nullptr;

    std::unique_ptr<mtmd_helper::gen_audio> gen;

    // Base models have no speaker identity of their own: without a reference every
    // request samples a new voice, so a reply split over several requests changes
    // voice mid-sentence. Pocket TTS goes further and emits near-silence without
    // one, so it is required at startup there.
    //
    // The library is keyed by name (a WAV's filename stem). std::map is chosen
    // over unordered_map on purpose: node addresses are stable across inserts,
    // so a bitmap resolved under voices_mtx stays valid while the generation
    // below runs with voices_mtx released, and listing comes out sorted.
    std::map<std::string, tts_voice> voices;
    std::string default_voice;  // "" only when the model runs with no reference
    std::string voices_dir;     // "" when no --tts-voices-dir was given
    std::mutex  voices_mtx;     // guards `voices`; deliberately not mtx

    mtmd_gen_audio_type type = MTMD_GEN_AUDIO_TYPE_NONE;
    bool lang_supported = false; // false for Pocket TTS: language is baked into the weights

    int32_t  n_batch   = 512;
    int32_t  n_predict = 512;
    int32_t  top_k     = 50;
    float    top_p     = 1.0f;
    uint32_t seed      = UINT32_MAX;

    // measured on the first successful generation, see TTS_DEFAULT_FPS
    double fps = TTS_DEFAULT_FPS;
    bool   fps_measured = false;

    std::mutex mtx;
};

static void print_usage(int, char ** argv) {
    LOG("\nexample usage:\n");
    LOG("\n    %s -m backbone.gguf -mm mmproj.gguf --port 8100", argv[0]);
    LOG("\n    %s -hf user/model --port 8100\n", argv[0]);
    LOG("\n    %s -m backbone.gguf -mm mmproj.gguf --tts-voices-dir voices/\n", argv[0]);
    LOG("\nnote: Pocket TTS models require --tts-speaker-file or --tts-voices-dir");
    LOG("\n\nthen:\n");
    LOG("\n    curl http://127.0.0.1:8100/v1/audio/speech -H \"Content-Type: application/json\" \\");
    LOG("\n         -d \"{\\\"input\\\":\\\"text to speak\\\",\\\"voice\\\":\\\"default\\\"}\" -o out.wav");
    LOG("\n    curl http://127.0.0.1:8100/v1/audio/voices\n");
    LOG("\n");
}

// ------------------------------------------------------------ voice library

// A voice name goes into a filename, so keep it to characters that cannot walk
// out of the directory or surprise a shell: letters, digits, dot, dash,
// underscore. Everything else folds to '-'. Returns "" if nothing usable is
// left, or if the result would be a dot-file or a Windows reserved name.
static std::string tts_sanitize_voice_name(const std::string & raw) {
    std::string out;
    for (char c : raw) {
        const unsigned char u = (unsigned char) c;
        if (std::isalnum(u) || c == '.' || c == '-' || c == '_') {
            out += (char) std::tolower(u);
        } else if (!out.empty() && out.back() != '-') {
            out += '-';
        }
        if (out.size() >= 64) {
            break;
        }
    }
    while (!out.empty() && (out.back() == '-' || out.back() == '.')) {
        out.pop_back();
    }
    if (out.empty() || out.front() == '.') {
        return "";
    }
    // reserved device names on Windows; harmless to reject everywhere
    static const char * reserved[] = {"con", "prn", "aux", "nul"};
    for (const char * r : reserved) {
        if (out == r) {
            return "";
        }
    }
    return out;
}

static uint32_t tts_rd_u32(const std::string & b, size_t off) {
    return  (uint32_t) (unsigned char) b[off]
         | ((uint32_t) (unsigned char) b[off + 1] << 8)
         | ((uint32_t) (unsigned char) b[off + 2] << 16)
         | ((uint32_t) (unsigned char) b[off + 3] << 24);
}

static uint16_t tts_rd_u16(const std::string & b, size_t off) {
    return (uint16_t) ((unsigned char) b[off] | ((uint16_t) (unsigned char) b[off + 1] << 8));
}

/**
 * Walk a RIFF/WAVE header far enough to be sure this is a WAV the decoder can
 * take, and to know how long it is. Deliberately shallow: the point is to
 * reject junk uploads with a clear message rather than to reimplement a
 * decoder, so anything past fmt/data is left to libmtmd.
 */
static bool tts_wav_probe(const std::string & bytes, double & out_seconds,
                          uint16_t & out_channels, std::string & err) {
    if (bytes.size() < 44 || bytes.compare(0, 4, "RIFF") != 0 || bytes.compare(8, 4, "WAVE") != 0) {
        err = "not a RIFF/WAVE file";
        return false;
    }

    uint32_t rate = 0, data_bytes = 0;
    uint16_t channels = 0, bits = 0;
    bool have_fmt = false, have_data = false;

    size_t off = 12;
    while (off + 8 <= bytes.size()) {
        const std::string id = bytes.substr(off, 4);
        const uint32_t    sz = tts_rd_u32(bytes, off + 4);
        const size_t      body = off + 8;
        if (id == "fmt " && sz >= 16 && body + 16 <= bytes.size()) {
            channels = tts_rd_u16(bytes, body + 2);
            rate     = tts_rd_u32(bytes, body + 4);
            bits     = tts_rd_u16(bytes, body + 14);
            have_fmt = true;
        } else if (id == "data") {
            // a truncated upload can claim more than it carries; trust the smaller
            data_bytes = (uint32_t) std::min<size_t>(sz, bytes.size() - body);
            have_data  = true;
            break;
        }
        if (sz > bytes.size()) {
            break;
        }
        off = body + sz + (sz & 1); // chunks are word aligned
    }

    if (!have_fmt || !have_data) {
        err = "WAV is missing a fmt or data chunk";
        return false;
    }
    if (channels == 0 || channels > 2) {
        err = "WAV must be mono or stereo";
        return false;
    }
    if (rate == 0 || bits == 0) {
        err = "WAV header has no sample rate or bit depth";
        return false;
    }

    out_channels = channels;
    out_seconds  = (double) data_bytes / ((double) rate * channels * (bits / 8.0));
    return true;
}

static const char TTS_B64[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static bool tts_base64_decode(const std::string & in, std::string & out) {
    int8_t rev[256];
    std::fill(std::begin(rev), std::end(rev), (int8_t) -1);
    for (int i = 0; i < 64; i++) {
        rev[(unsigned char) TTS_B64[i]] = (int8_t) i;
    }

    uint32_t acc = 0;
    int      bits = 0;
    out.clear();
    out.reserve(in.size() * 3 / 4 + 3);
    for (char c : in) {
        if (c == '=' ) {
            break;
        }
        if (c == '\n' || c == '\r' || c == ' ' || c == '\t') {
            continue;
        }
        const int8_t v = rev[(unsigned char) c];
        if (v < 0) {
            return false;
        }
        acc = (acc << 6) | (uint32_t) v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out += (char) ((acc >> bits) & 0xFF);
        }
    }
    return true;
}

// caller must hold srv.voices_mtx. Returns nullptr and fills err on failure.
// The returned pointer outlives the lock: std::map nodes do not move, and the
// library is only ever inserted into.
static mtmd_bitmap * tts_voice_bitmap(tts_server & srv, tts_voice & v, std::string & err) {
    if (!v.bitmap) {
        auto wrapper = mtmd_helper_bitmap_init_from_file(srv.mctx, v.path.c_str(), false);
        if (!wrapper.bitmap) {
            err = "failed to decode reference audio for voice '" + v.name + "'";
            return nullptr;
        }
        v.bitmap.reset(wrapper.bitmap);
        LOG_INF("voice '%s' loaded from %s\n", v.name.c_str(), v.path.c_str());
    }
    return v.bitmap.get();
}

static json tts_voices_json(tts_server & srv) {
    std::lock_guard<std::mutex> lock(srv.voices_mtx);
    json list = json::array();
    for (const auto & kv : srv.voices) {
        list.push_back({
            {"id",     kv.second.name},
            {"name",   kv.second.name},
            {"file",   std::filesystem::path(kv.second.path).filename().string()},
            {"loaded", kv.second.bitmap != nullptr},
        });
    }
    return json{
        {"object",   "list"},
        {"default",  srv.default_voice},
        {"writable", !srv.voices_dir.empty()},
        {"voices",   list},
    };
}

static std::string tts_voice_names(tts_server & srv) {
    std::lock_guard<std::mutex> lock(srv.voices_mtx);
    std::string out;
    for (const auto & kv : srv.voices) {
        if (!out.empty()) {
            out += ", ";
        }
        out += kv.first;
    }
    return out;
}

// caller must hold srv.mtx
static bool tts_synthesize(tts_server & srv, const std::string & input, const std::string & lang,
                           mtmd_bitmap * speaker,
                           int32_t max_frames, std::vector<char> & out_wav, int32_t & out_rate,
                           int & out_frames, double & out_audio_s) {
    // the pipeline is reused across requests, so state living outside it must be
    // dropped here or the previous utterance bleeds into this one
    srv.gen->reset();
    llama_memory_clear(llama_get_memory(srv.lctx), true);
    common_sampler_reset(srv.smpl);

    mtmd_helper_gen_audio_inp inp{};
    inp.seq_id      = 0;
    inp.prompt      = input.c_str();
    inp.prompt_len  = input.size();
    // Pocket TTS has one set of weights per language and ignores this field;
    // pass nothing rather than a language it cannot honour.
    inp.lang        = srv.lang_supported ? lang.c_str() : nullptr;
    inp.speaker_ref = speaker;
    inp.top_k       = srv.top_k;
    inp.top_p       = srv.top_p;
    inp.seed        = srv.seed;
    inp.out_type    = MTMD_HELPER_GEN_AUDIO_OUTTYPE_WAV;

    if (srv.gen->set_input(&inp) != 0) {
        LOG_ERR("set_input failed\n");
        return false;
    }

    for (;;) {
        int32_t ret = srv.gen->step_prompt(srv.n_batch);
        if (ret < 0) {
            LOG_ERR("prompt processing failed\n");
            return false;
        }
        if (ret == 0) {
            break;
        }
    }

    // note: some pipelines ignore this token and use the hidden state instead
    auto sample_semantic_code = [&]() -> llama_token {
        llama_token t = common_sampler_sample(srv.smpl, srv.lctx, -1);
        common_sampler_accept(srv.smpl, t, true);
        return t;
    };

    // runaway cap: the per-request budget can only lower the startup limit
    const int n_max = max_frames > 0 ? std::min(max_frames, srv.n_predict) : srv.n_predict;

    int n_frames = 0;
    llama_token   sampled = sample_semantic_code();
    const float * h_state = llama_get_embeddings_ith(srv.lctx, -1);

    bool stop = false;
    while (!stop && n_frames < n_max) {
        const float * h_next = nullptr;

        // stage 2+3: semantic --> acoustic details --> audio waveform
        //            step_gen() runs both stages and returns new h_state for next step
        if (srv.gen->step_gen(sampled, h_state, &h_next, &stop) != 0) {
            LOG_ERR("step_gen failed at frame %d\n", n_frames);
            return false;
        }
        if (!h_next) {
            break; // stopped without generating a frame
        }

        n_frames++;
        h_state = h_next;
        sampled = sample_semantic_code();
    }

    if (!stop && n_frames >= n_max) {
        LOG_WRN("hit the %d frame cap without an end-of-speech, output may be truncated\n", n_max);
    }

    const char * data      = nullptr;
    size_t       data_len  = 0;
    int64_t      n_samples = 0;
    if (srv.gen->get_output(&out_rate, &data, &data_len, &n_samples) != 0) {
        LOG_ERR("get_output failed\n");
        return false;
    }

    out_wav.assign(data, data + data_len);
    out_frames  = n_frames;
    out_audio_s = out_rate > 0 ? (double) n_samples / out_rate : 0.0;

    // derive the model's frame rate from what it actually produced, so the
    // seconds-based budget below does not depend on the hardcoded fallback
    if (n_frames > 0 && out_audio_s > 0.0) {
        srv.fps          = n_frames / out_audio_s;
        srv.fps_measured = true;
    }

    return true;
}

static void send_error(httplib::Response & res, int status, const std::string & msg) {
    res.status = status;
    res.set_content(json{{"error", {{"message", msg}}}}.dump(), "application/json");
}

int main(int argc, char ** argv) {
    common_params params;

    common_init();

    if (!common_params_parse(argc, argv, params, LLAMA_EXAMPLE_TTS, print_usage)) {
        return 1;
    }

    mtmd_helper_log_set(common_log_default_callback, nullptr);

    if (params.mmproj.path.empty()) {
        LOG_ERR("no mmproj provided, use --mmproj\n");
        return 1;
    }

    // always enable embd, so that we can pass hidden states to the audio generation helper
    params.embedding = true;

    llama_backend_init();
    llama_numa_init(params.numa);

    auto llama_init = common_init_from_params(params);
    llama_model * model = llama_init->model();

    tts_server srv;
    srv.lctx = llama_init->context();
    srv.smpl = llama_init->sampler(0);
    if (!model || !srv.lctx) {
        LOG_ERR("failed to init model/context\n");
        return 1;
    }
    srv.vocab     = llama_model_get_vocab(model);
    srv.n_batch   = params.n_batch;
    srv.n_predict = params.n_predict > 0 ? params.n_predict : 512;
    srv.top_k     = params.sampling.top_k;
    srv.top_p     = params.sampling.top_p;
    srv.seed      = params.sampling.seed;

    mtmd_context_params mtmd_params = mtmd_context_params_default();
    mtmd_params.use_gpu = params.mmproj_use_gpu;
    mtmd::context_ptr mctx(mtmd_init_from_file(params.mmproj.path.c_str(), model, mtmd_params));
    if (!mctx) {
        LOG_ERR("failed to load mmproj %s\n", params.mmproj.path.c_str());
        return 1;
    }

    const mtmd_gen_audio_info info = mtmd_gen_audio_get_info(mctx.get());
    if (info.type == MTMD_GEN_AUDIO_TYPE_NONE) {
        LOG_ERR("mmproj does not support audio generation\n");
        return 1;
    }
    srv.type = info.type;
    // only Qwen3-TTS carries all languages in one set of weights
    srv.lang_supported = info.type == MTMD_GEN_AUDIO_TYPE_QWEN3TTS;

    srv.mctx = mctx.get();
    srv.gen.reset(new mtmd_helper::gen_audio(srv.lctx, srv.mctx));

    // --- voice library ----------------------------------------------------
    // --tts-speaker-file still works and becomes the voice named "default";
    // --tts-voices-dir adds one voice per WAV, named after the file's stem.
    if (!params.tts_speaker_file.empty()) {
        // fail fast on a bad path, the way the single-speaker form always did
        auto wrapper = mtmd_helper_bitmap_init_from_file(srv.mctx, params.tts_speaker_file.c_str(), false);
        if (!wrapper.bitmap) {
            LOG_ERR("failed to load speaker file %s\n", params.tts_speaker_file.c_str());
            return 1;
        }
        tts_voice v;
        v.name = "default";
        v.path = params.tts_speaker_file;
        v.bitmap.reset(wrapper.bitmap);
        srv.voices.emplace(v.name, std::move(v));
        srv.default_voice = "default";
        LOG_INF("voice 'default': %s\n", params.tts_speaker_file.c_str());
    }

    if (!params.tts_voices_dir.empty()) {
        namespace fs = std::filesystem;
        std::error_code ec;
        const fs::path dir = fs::u8path(params.tts_voices_dir);
        if (!fs::is_directory(dir, ec)) {
            LOG_ERR("--tts-voices-dir is not a directory: %s\n", params.tts_voices_dir.c_str());
            return 1;
        }
        srv.voices_dir = fs::absolute(dir, ec).string();

        std::vector<fs::path> wavs;
        for (const auto & entry : fs::directory_iterator(dir, ec)) {
            if (!entry.is_regular_file(ec)) {
                continue;
            }
            std::string ext = entry.path().extension().string();
            std::transform(ext.begin(), ext.end(), ext.begin(),
                           [](unsigned char c) { return (char) std::tolower(c); });
            if (ext == ".wav") {
                wavs.push_back(entry.path());
            }
        }
        std::sort(wavs.begin(), wavs.end());

        for (const auto & p : wavs) {
            const std::string name = tts_sanitize_voice_name(p.stem().string());
            if (name.empty()) {
                LOG_WRN("skipping %s: no usable voice name\n", p.string().c_str());
                continue;
            }
            // a file already claiming a name (e.g. the speaker file's "default")
            // wins, so an explicit --tts-speaker-file is never shadowed
            if (srv.voices.count(name)) {
                continue;
            }
            tts_voice v;
            v.name = name;
            v.path = p.string();
            srv.voices.emplace(name, std::move(v)); // decoded on first use
            LOG_INF("voice '%s': %s\n", name.c_str(), p.string().c_str());
        }
        if (srv.default_voice.empty() && !srv.voices.empty()) {
            srv.default_voice = srv.voices.count("default") ? "default" : srv.voices.begin()->first;
        }
        LOG_INF("voice library: %zu voice(s) in %s, default '%s'\n",
                srv.voices.size(), srv.voices_dir.c_str(), srv.default_voice.c_str());
    }

    if (srv.voices.empty()) {
        if (srv.type == MTMD_GEN_AUDIO_TYPE_POCKETTTS) {
            // Pocket TTS produces near-silence without a reference, so refuse to
            // serve rather than answer every request with an unusable WAV
            LOG_ERR("Pocket TTS requires a speaker reference, pass --tts-speaker-file <wav/mp3> or --tts-voices-dir <dir>\n");
            return 1;
        }
        LOG_WRN("no speaker reference given: a Base model picks a new voice per request\n");
    }

    httplib::Server http;

    http.Get("/health", [](const httplib::Request &, httplib::Response & res) {
        res.set_content(json{{"status", "ok"}}.dump(), "application/json");
    });

    http.Post("/v1/audio/speech", [&srv](const httplib::Request & req, httplib::Response & res) {
        json body;
        try {
            body = json::parse(req.body);
        } catch (const std::exception & e) {
            send_error(res, 400, std::string("invalid JSON: ") + e.what());
            return;
        }

        if (!body.contains("input") || !body.at("input").is_string()) {
            send_error(res, 400, "missing required string field 'input'");
            return;
        }
        const std::string input = body.at("input").get<std::string>();
        if (input.empty()) {
            send_error(res, 400, "'input' must not be empty");
            return;
        }
        if (input.size() > TTS_MAX_INPUT) {
            send_error(res, 400, "'input' exceeds " + std::to_string(TTS_MAX_INPUT) + " characters");
            return;
        }

        if (body.contains("response_format") && body.at("response_format").is_string()) {
            const std::string fmt = body.at("response_format").get<std::string>();
            if (fmt != "wav") {
                send_error(res, 400, "only 'wav' response_format is supported");
                return;
            }
        }

        std::string lang = "en";
        if (body.contains("lang") && body.at("lang").is_string()) {
            lang = body.at("lang").get<std::string>();
            if (!srv.lang_supported) {
                // one model per language, so the field cannot be honoured; say so
                // in a header instead of failing a request that is otherwise fine
                LOG_WRN("ignoring 'lang': this model's language is fixed by its weights\n");
                res.set_header("X-TTS-Lang-Ignored", "1");
            }
        }

        // stops a runaway generation from padding out to the frame limit
        int32_t max_frames = 0;
        if (body.contains("max_frames") && body.at("max_frames").is_number_integer()) {
            max_frames = body.at("max_frames").get<int32_t>();
            if (max_frames <= 0) {
                send_error(res, 400, "'max_frames' must be positive");
                return;
            }
        }
        // convenience form of the same cap, converted with the model's frame rate
        if (body.contains("max_seconds") && body.at("max_seconds").is_number()) {
            const double max_seconds = body.at("max_seconds").get<double>();
            if (max_seconds <= 0.0) {
                send_error(res, 400, "'max_seconds' must be positive");
                return;
            }
            const int32_t from_seconds = (int32_t) std::ceil(max_seconds * srv.fps);
            max_frames = max_frames > 0 ? std::min(max_frames, from_seconds) : from_seconds;
        }

        // OpenAI's 'voice' field. Resolved (and decoded, once) before the
        // generation mutex is taken, so listing voices or uploading one is not
        // blocked by an utterance in flight. The pointer stays valid afterwards:
        // the library is insert-only and std::map nodes do not move.
        mtmd_bitmap * speaker = nullptr;
        std::string voice_name = srv.default_voice;
        if (body.contains("voice") && body.at("voice").is_string()) {
            voice_name = body.at("voice").get<std::string>();
        }
        if (!voice_name.empty()) {
            std::string err;
            {
                std::lock_guard<std::mutex> lock(srv.voices_mtx);
                auto it = srv.voices.find(voice_name);
                if (it == srv.voices.end()) {
                    err = "unknown voice '" + voice_name + "'";
                } else {
                    speaker = tts_voice_bitmap(srv, it->second, err);
                }
            }
            if (!speaker) {
                send_error(res, 400, err + "; available: " + tts_voice_names(srv));
                return;
            }
        }

        std::vector<char> wav;
        int32_t rate    = 0;
        int     frames  = 0;
        double  audio_s = 0.0;

        const int64_t t_start_us = ggml_time_us();
        {
            std::lock_guard<std::mutex> lock(srv.mtx);
            if (!tts_synthesize(srv, input, lang, speaker, max_frames, wav, rate, frames, audio_s)) {
                send_error(res, 500, "synthesis failed");
                return;
            }
        }
        const double t_s = (ggml_time_us() - t_start_us) / 1e6;

        LOG_INF("synthesized %d frames, %zu bytes (%d Hz), audio %.2fs in %.2fs (%.2fx realtime)%s%s\n",
                frames, wav.size(), rate, audio_s, t_s, t_s > 0 ? audio_s / t_s : 0.0,
                voice_name.empty() ? "" : ", voice ", voice_name.c_str());

        if (!voice_name.empty()) {
            res.set_header("X-TTS-Voice", voice_name);
        }
        res.set_content(wav.data(), wav.size(), "audio/wav");
    });

    http.Get("/v1/audio/voices", [&srv](const httplib::Request &, httplib::Response & res) {
        res.set_content(tts_voices_json(srv).dump(), "application/json");
    });

    // Save a new reference clip into --tts-voices-dir and offer it immediately.
    // This is the "clone my voice" path: the caller records ~10 s, posts it, and
    // the next /v1/audio/speech can name it.
    http.Post("/v1/audio/voices", [&srv](const httplib::Request & req, httplib::Response & res) {
        if (srv.voices_dir.empty()) {
            send_error(res, 409, "this server was started without --tts-voices-dir, so voices cannot be added");
            return;
        }

        json body;
        try {
            body = json::parse(req.body);
        } catch (const std::exception & e) {
            send_error(res, 400, std::string("invalid JSON: ") + e.what());
            return;
        }
        if (!body.contains("name") || !body.at("name").is_string()) {
            send_error(res, 400, "missing required string field 'name'");
            return;
        }
        if (!body.contains("data") || !body.at("data").is_string()) {
            send_error(res, 400, "missing required string field 'data' (base64 WAV)");
            return;
        }

        const std::string name = tts_sanitize_voice_name(body.at("name").get<std::string>());
        if (name.empty()) {
            send_error(res, 400, "'name' has no letters or digits to make a voice name from");
            return;
        }

        std::string wav;
        if (!tts_base64_decode(body.at("data").get<std::string>(), wav)) {
            send_error(res, 400, "'data' is not valid base64");
            return;
        }
        if (wav.size() > TTS_MAX_VOICE_BYTES) {
            send_error(res, 400, "reference clip is larger than "
                       + std::to_string(TTS_MAX_VOICE_BYTES / (1024 * 1024)) + " MB");
            return;
        }

        double   seconds  = 0.0;
        uint16_t channels = 0;
        std::string err;
        if (!tts_wav_probe(wav, seconds, channels, err)) {
            send_error(res, 400, err);
            return;
        }
        if (seconds < TTS_VOICE_MIN_SECONDS || seconds > TTS_VOICE_MAX_SECONDS) {
            char msg[160];
            snprintf(msg, sizeof(msg),
                     "reference clip is %.1fs; it must be between %.0f and %.0f seconds",
                     seconds, TTS_VOICE_MIN_SECONDS, TTS_VOICE_MAX_SECONDS);
            send_error(res, 400, msg);
            return;
        }

        {
            std::lock_guard<std::mutex> lock(srv.voices_mtx);
            if (srv.voices.count(name)) {
                send_error(res, 409, "a voice named '" + name + "' already exists");
                return;
            }
        }

        const std::string path =
            (std::filesystem::path(srv.voices_dir) / (name + ".wav")).string();
        {
            // written whole before the library learns about it, so a concurrent
            // request can never decode a half-flushed file
            FILE * f = fopen(path.c_str(), "wb");
            if (!f) {
                send_error(res, 500, "could not write " + path);
                return;
            }
            const size_t n = fwrite(wav.data(), 1, wav.size(), f);
            const bool   ok = n == wav.size() && fclose(f) == 0;
            if (!ok) {
                std::remove(path.c_str());
                send_error(res, 500, "could not write " + path);
                return;
            }
        }

        // decode now rather than on first use: a clip libmtmd cannot read should
        // fail the upload, not the first request that happens to select it
        tts_voice v;
        v.name = name;
        v.path = path;
        {
            std::lock_guard<std::mutex> lock(srv.voices_mtx);
            auto inserted = srv.voices.emplace(name, std::move(v));
            std::string load_err;
            if (!tts_voice_bitmap(srv, inserted.first->second, load_err)) {
                srv.voices.erase(inserted.first);
                std::remove(path.c_str());
                send_error(res, 400, "the speech model could not decode that clip: " + load_err);
                return;
            }
            if (srv.default_voice.empty()) {
                srv.default_voice = name;
            }
        }

        LOG_INF("added voice '%s' (%.1fs, %u channel(s)) -> %s\n",
                name.c_str(), seconds, (unsigned) channels, path.c_str());
        res.status = 201;
        res.set_content(json{
            {"id",      name},
            {"name",    name},
            {"file",    name + ".wav"},
            {"seconds", seconds},
        }.dump(), "application/json");
    });

    LOG_INF("model: %s pipeline%s%s\n",
            srv.type == MTMD_GEN_AUDIO_TYPE_POCKETTTS ? "Pocket TTS" : "Qwen3-TTS",
            info.model_variant ? ", variant " : "",
            info.model_variant ? info.model_variant : "");
    LOG_INF("listening on http://%s:%d\n", params.hostname.c_str(), params.port);
    if (!http.listen(params.hostname, params.port)) {
        LOG_ERR("failed to listen on %s:%d\n", params.hostname.c_str(), params.port);
        return 1;
    }

    llama_backend_free();
    return 0;
}
