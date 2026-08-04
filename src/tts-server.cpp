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

struct tts_server {
    llama_context     * lctx  = nullptr;
    mtmd_context      * mctx  = nullptr;
    common_sampler    * smpl  = nullptr;
    const llama_vocab * vocab = nullptr;

    std::unique_ptr<mtmd_helper::gen_audio> gen;

    // Base models have no speaker identity of their own: without a reference every
    // request samples a new voice, so a reply split over several requests changes
    // voice mid-sentence. Loaded once, reused by every request.
    mtmd::bitmap_ptr speaker;

    int32_t n_batch   = 512;
    int32_t n_predict = 512;
    int32_t top_k     = 50;
    float   top_p     = 1.0f;

    std::mutex mtx;
};

static void print_usage(int, char ** argv) {
    LOG("\nexample usage:\n");
    LOG("\n    %s -m backbone.gguf -mm mmproj.gguf --port 8100", argv[0]);
    LOG("\n    %s -hf user/model --port 8100\n", argv[0]);
    LOG("\nthen:\n");
    LOG("\n    curl http://127.0.0.1:8100/v1/audio/speech -H \"Content-Type: application/json\" \\");
    LOG("\n         -d \"{\\\"input\\\":\\\"text to speak\\\"}\" -o out.wav\n");
    LOG("\n");
}

// caller must hold srv.mtx
static bool tts_synthesize(tts_server & srv, const std::string & input, const std::string & lang,
                           int32_t max_frames, std::vector<char> & out_wav, int32_t & out_rate,
                           int & out_frames) {
    // the pipeline is reused across requests, so state living outside it must be
    // dropped here or the previous utterance bleeds into this one
    llama_memory_clear(llama_get_memory(srv.lctx), true);
    common_sampler_reset(srv.smpl);

    mtmd_helper_gen_audio_inp inp{};
    inp.seq_id     = 0;
    inp.prompt     = input.c_str();
    inp.prompt_len = input.size();
    inp.lang       = lang.c_str();
    inp.speaker_ref = srv.speaker.get();
    inp.top_k      = srv.top_k;
    inp.top_p      = srv.top_p;
    inp.out_type   = MTMD_HELPER_GEN_AUDIO_OUTTYPE_WAV;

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

    auto sample_semantic_code = [&]() -> llama_token {
        llama_token t = common_sampler_sample(srv.smpl, srv.lctx, -1);
        common_sampler_accept(srv.smpl, t, true);
        return t;
    };

    const int n_max = max_frames > 0 ? std::min(max_frames, srv.n_predict) : srv.n_predict;

    int n_frames = 0;
    llama_token   sampled = sample_semantic_code();
    const float * h_state = llama_get_embeddings_ith(srv.lctx, -1);

    for (; n_frames < n_max && !llama_vocab_is_eog(srv.vocab, sampled); n_frames++) {
        const float * h_next = nullptr;
        if (srv.gen->step_gen(sampled, h_state, &h_next) != 0) {
            LOG_ERR("step_gen failed at frame %d\n", n_frames);
            return false;
        }
        h_state = h_next;
        sampled = sample_semantic_code();
    }

    const char * data     = nullptr;
    size_t       data_len = 0;
    if (srv.gen->get_output(&out_rate, &data, &data_len) != 0) {
        LOG_ERR("get_output failed\n");
        return false;
    }

    out_wav.assign(data, data + data_len);
    out_frames = n_frames;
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

    mtmd_context_params mtmd_params = mtmd_context_params_default();
    mtmd_params.use_gpu = params.mmproj_use_gpu;
    mtmd::context_ptr mctx(mtmd_init_from_file(params.mmproj.path.c_str(), model, mtmd_params));
    if (!mctx) {
        LOG_ERR("failed to load mmproj %s\n", params.mmproj.path.c_str());
        return 1;
    }
    if (mtmd_gen_audio_get_info(mctx.get()).type == MTMD_GEN_AUDIO_TYPE_NONE) {
        LOG_ERR("mmproj does not support audio generation\n");
        return 1;
    }
    srv.mctx = mctx.get();
    srv.gen.reset(new mtmd_helper::gen_audio(srv.lctx, srv.mctx));

    if (!params.tts_speaker_file.empty()) {
        auto wrapper = mtmd_helper_bitmap_init_from_file(srv.mctx, params.tts_speaker_file.c_str(), false);
        if (!wrapper.bitmap) {
            LOG_ERR("failed to load speaker file %s\n", params.tts_speaker_file.c_str());
            return 1;
        }
        srv.speaker.reset(wrapper.bitmap);
        LOG_INF("speaker reference: %s\n", params.tts_speaker_file.c_str());
    } else {
        LOG_WRN("no --tts-speaker-file given: a Base model picks a new voice per request\n");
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

        std::vector<char> wav;
        int32_t rate   = 0;
        int     frames = 0;

        const int64_t t_start_us = ggml_time_us();
        {
            std::lock_guard<std::mutex> lock(srv.mtx);
            if (!tts_synthesize(srv, input, lang, max_frames, wav, rate, frames)) {
                send_error(res, 500, "synthesis failed");
                return;
            }
        }
        const double t_s = (ggml_time_us() - t_start_us) / 1e6;

        LOG_INF("synthesized %d frames, %zu bytes (%d Hz) in %.2fs\n", frames, wav.size(), rate, t_s);

        res.set_content(wav.data(), wav.size(), "audio/wav");
    });

    LOG_INF("listening on http://%s:%d\n", params.hostname.c_str(), params.port);
    if (!http.listen(params.hostname, params.port)) {
        LOG_ERR("failed to listen on %s:%d\n", params.hostname.c_str(), params.port);
        return 1;
    }

    llama_backend_free();
    return 0;
}
