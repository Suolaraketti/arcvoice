// Writes down what is said in wav files, with LFM3-Audio's own recogniser
// through llama.cpp. transcribe <model.gguf> <mmproj.gguf> <file.wav>...
#include <llama/llama.h>
#include <llama/mtmd.h>
#include <llama/mtmd-helper.h>
#include <stdio.h>
#include <string.h>
static void quiet(enum ggml_log_level level, const char *text, void *u) { if (level >= GGML_LOG_LEVEL_ERROR) fputs(text, stderr); }
int main(int argc, char **argv) {
    llama_log_set(quiet, NULL); mtmd_helper_log_set(quiet, NULL); llama_backend_init();
    struct llama_model_params mp = llama_model_default_params(); mp.n_gpu_layers = -1;
    struct llama_model *model = llama_model_load_from_file(argv[1], mp); if (!model) return 1;
    struct llama_context_params cp = llama_context_default_params(); cp.n_ctx = 2048; cp.n_batch = 512;
    struct llama_context *ctx = llama_init_from_model(model, cp); if (!ctx) return 2;
    struct mtmd_context_params mm = mtmd_context_params_default(); mm.use_gpu = true; mm.warmup = false; mm.print_timings = false;
    mtmd_context *audio = mtmd_init_from_file(argv[2], model, mm); if (!audio) return 3;
    const struct llama_vocab *vocab = llama_model_get_vocab(model);
    char prompt[512];
    snprintf(prompt, sizeof prompt, "<|startoftext|><|im_start|>system\nPerform ASR in English.<|im_end|>\n<|im_start|>user\n%s<|im_end|>\n<|im_start|>assistant\n", mtmd_default_marker());
    struct llama_sampler *greedy = llama_sampler_init_greedy();
    for (int f = 3; f < argc; f++) {
        struct mtmd_helper_init_opt opt; memset(&opt, 0, sizeof opt);
        struct mtmd_helper_bitmap_wrapper wrap = mtmd_helper_bitmap_init_from_file(audio, argv[f], false, opt);
        if (!wrap.bitmap) { printf("%s: unreadable\n", argv[f]); continue; }
        mtmd_input_text text = { prompt, strlen(prompt), false, true };
        mtmd_input_chunks *chunks = mtmd_input_chunks_init(); const mtmd_bitmap *maps[1] = { wrap.bitmap };
        if (mtmd_tokenize(audio, chunks, &text, maps, 1)) { printf("tokenize failed\n"); return 4; }
        llama_memory_clear(llama_get_memory(ctx), true); llama_pos past = 0;
        if (mtmd_helper_eval_chunks(audio, ctx, chunks, 0, 0, 512, true, &past)) { printf("eval failed\n"); return 5; }
        printf("%s\t", strrchr(argv[f], '/') ? strrchr(argv[f], '/') + 1 : argv[f]);
        for (int i = 0; i < 200; i++) {
            llama_token t = llama_sampler_sample(greedy, ctx, -1); if (llama_vocab_is_eog(vocab, t)) break;
            char piece[128]; int n = llama_token_to_piece(vocab, t, piece, sizeof piece, 0, false); fwrite(piece, 1, n > 0 ? n : 0, stdout);
            if (llama_decode(ctx, llama_batch_get_one(&t, 1))) break;
        }
        printf("\n"); fflush(stdout); mtmd_input_chunks_free(chunks); mtmd_bitmap_free(wrap.bitmap);
    }
    llama_sampler_free(greedy); mtmd_free(audio); llama_free(ctx); llama_model_free(model); return 0;
}
