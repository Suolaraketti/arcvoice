// Speaks sentences with LFM3-Audio through the llama.cpp library, the way
// the app would: one loaded model, many sentences. Prints time per sentence.
#include <llama/llama.h>
#include <llama/mtmd.h>
#include <llama/mtmd-helper.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mach/mach_time.h>

static double now(void) { static mach_timebase_info_data_t t; if (!t.denom) mach_timebase_info(&t); return (double)mach_absolute_time() * t.numer / t.denom / 1e9; }
static void quiet(enum ggml_log_level level, const char *text, void *u) { if (getenv("LOUD") || level >= GGML_LOG_LEVEL_ERROR) fputs(text, stderr); }

int main(int argc, char **argv) {
    const char *model_path = argv[1], *mmproj_path = argv[2]; int ctx_size = atoi(argv[3]); int gpu = atoi(argv[4]);
    llama_log_set(quiet, NULL); mtmd_helper_log_set(quiet, NULL);
    llama_backend_init();
    struct llama_model_params mp = llama_model_default_params(); mp.n_gpu_layers = gpu ? -1 : 0;
    double t0 = now();
    struct llama_model *model = llama_model_load_from_file(model_path, mp); if (!model) return 1;
    struct llama_context_params cp = llama_context_default_params();
    cp.n_ctx = ctx_size; cp.n_batch = 512; cp.embeddings = true; cp.n_threads = 2; cp.n_threads_batch = 2;
    struct llama_context *lctx = llama_init_from_model(model, cp); if (!lctx) return 2;
    struct mtmd_context_params mm = mtmd_context_params_default(); mm.use_gpu = gpu; mm.n_threads = 2; mm.warmup = false;
    mtmd_context *mctx = mtmd_init_from_file(mmproj_path, model, mm); if (!mctx) return 3;
    mtmd_helper_gen_audio *gen = mtmd_helper_gen_audio_init(lctx, mctx); if (!gen) return 4;
    fprintf(stderr, "SYS %s\n", llama_print_system_info());
    printf("loaded in %.1f s, n_ctx %u\n", now() - t0, llama_n_ctx(lctx));

    const struct llama_vocab *vocab = llama_model_get_vocab(model);
    const char *bos = llama_vocab_get_text(vocab, llama_vocab_bos(vocab));
    struct llama_sampler *smpl = llama_sampler_chain_init(llama_sampler_chain_default_params());
    llama_sampler_chain_add(smpl, llama_sampler_init_top_k(40));
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.8f));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(7));

    for (int s = 5; s < argc; s++) {
        char prompt[4096];
        snprintf(prompt, sizeof prompt, "%s<|im_start|>system\nPerform TTS in American English using a female voice.<|im_end|>\n<|im_start|>user\n%s<|im_end|>\n<|im_start|>assistant\n<|audio_start|>", bos, argv[s]);
        double t1 = now();
        llama_memory_clear(llama_get_memory(lctx), true);
        mtmd_helper_gen_audio_reset(gen);
        struct mtmd_helper_gen_audio_inp inp = mtmd_helper_gen_audio_inp_default();
        inp.seq_id = 0; inp.prompt = prompt; inp.prompt_len = strlen(prompt); inp.lang = "en"; inp.seed = 7;
        inp.out_type = MTMD_HELPER_GEN_AUDIO_OUTTYPE_WAV;
        int r = mtmd_helper_gen_audio_set_input(gen, &inp); if (r) { printf("set_input %d\n", r); return 5; }
        while ((r = mtmd_helper_gen_audio_step_prompt(gen, llama_n_batch(lctx))) > 0) {}
        if (r < 0) { printf("prompt failed\n"); return 6; }
        llama_token tok = llama_sampler_sample(smpl, lctx, -1);
        const float *h = llama_get_embeddings_ith(lctx, -1);
        int frames = 0, limit = mtmd_helper_gen_audio_max_frames(gen); if (limit <= 0) limit = 1500; bool stop = false;
        while (!stop && frames < limit) {
            const float *next = NULL;
            if (mtmd_helper_gen_audio_step_gen(gen, tok, h, &next, &stop)) { printf("step_gen failed\n"); return 7; }
            if (!next) break;
            frames++; h = next; tok = llama_sampler_sample(smpl, lctx, -1);
        }
        int32_t rate = 0; const char *data = NULL; size_t len = 0; int64_t n = 0;
        if (mtmd_helper_gen_audio_get_output(gen, &rate, &data, &len, &n)) { printf("output failed\n"); return 8; }
        double took = now() - t1, audio = rate ? (double)n / rate : 0;
        printf("sentence %d: %d frames, %.2f s audio in %.2f s = %.2fx (limit %d)\n", s - 4, frames, audio, took, audio / took, limit);
        char name[64]; snprintf(name, sizeof name, "out%d.wav", s - 4); FILE *f = fopen(name, "wb"); fwrite(data, 1, len, f); fclose(f);
    }
    llama_sampler_free(smpl); mtmd_helper_gen_audio_free(gen); mtmd_free(mctx); llama_free(lctx); llama_model_free(model); llama_backend_free();
    return 0;
}
