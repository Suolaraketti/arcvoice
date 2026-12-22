// The inner loop of shrink.py: rounds one column at a time to the row
// group's own values, and moves each error onto the columns after it.
// clang -O3 -shared -o .cache/bin/round.dylib round.c -framework Accelerate
#include <Accelerate/Accelerate.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>

void round_columns(float *w, const float *u, const float *table, unsigned char *index,
                   int rows, int cols, int n, int group) {
    enum { B = 128 };
    float *errors = malloc(sizeof(float) * rows * B);
    for (int a = 0; a < cols; a += B) {
        int width = cols - a < B ? cols - a : B;
        dispatch_apply((rows + 63) / 64, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t part) {
            for (int r = (int)part * 64; r < rows && r < ((int)part + 1) * 64; r++) {
                float *row = w + (size_t)r * cols + a, *err = errors + (size_t)r * B;
                const float *t = table + (size_t)(r / group) * n;
                for (int j = 0; j < width; j++) {
                    int lo = 0, hi = n - 1;
                    while (lo < hi) { int m = (lo + hi) / 2; if (row[j] > 0.5f * (t[m] + t[m + 1])) lo = m + 1; else hi = m; }
                    index[(size_t)r * cols + a + j] = lo;
                    const float *line = u + (size_t)(a + j) * cols + a;
                    float e = err[j] = (row[j] - t[lo]) / line[j];
                    for (int k = j + 1; k < width; k++) row[k] -= e * line[k];
                }
            }
        });
        int rest = cols - a - width;
        if (rest > 0) cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, rows, rest, width, -1, errors, B,
                                  u + (size_t)a * cols + a + width, cols, 1, w + a + width, cols);
    }
    free(errors);
}
