#include "CMediaPipe.h"
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>

// Struct layouts match the MediaPipe Tasks C API shipped in the 0.10.x dylib
// (same layouts as the Python ctypes bindings of that version).

#define RUNNING_MODE_VIDEO  2
#define IMAGE_FORMAT_SRGB   1

struct BaseOptionsC {
    const char* model_asset_buffer;
    unsigned int model_asset_buffer_count;
    const char* model_asset_path;
    int delegate;
    int host_environment;
    int host_system;
    const char* host_version;
    const char* ca_bundle_path;
};

struct NormalizedLandmarkC {
    float x, y, z;
    bool has_visibility;
    float visibility;
    bool has_presence;
    float presence;
    const char* name;
};

struct NormalizedLandmarksC {
    struct NormalizedLandmarkC* landmarks;
    uint32_t landmarks_count;
};

struct MatrixC {
    uint32_t rows;
    uint32_t cols;
    float* data;
};

// mediapipe/tasks/c/components/containers/category.h
struct CategoryC {
    int index;
    float score;
    char* category_name;
    char* display_name;
};

struct CategoriesC {
    struct CategoryC* categories;
    uint32_t categories_count;
};

struct FaceLandmarkerResultC {
    struct NormalizedLandmarksC* face_landmarks;
    uint32_t face_landmarks_count;
    struct CategoriesC* face_blendshapes;
    uint32_t face_blendshapes_count;
    struct MatrixC* facial_transformation_matrixes;
    uint32_t facial_transformation_matrixes_count;
};

typedef void (*result_callback_fn)(int, const struct FaceLandmarkerResultC*, void*, int64_t);

struct FaceLandmarkerOptionsC {
    struct BaseOptionsC base_options;
    int running_mode;
    int num_faces;
    float min_face_detection_confidence;
    float min_face_presence_confidence;
    float min_tracking_confidence;
    bool output_face_blendshapes;
    bool output_facial_transformation_matrixes;
    result_callback_fn result_callback;
};

struct ImageProcessingOptionsC {
    int rotation_degrees;
    bool mirrored;
};

typedef int (*MpCreateFn)(struct FaceLandmarkerOptionsC*, void**);
typedef int (*MpDetectVideoFn)(void*, void*, struct ImageProcessingOptionsC*, int64_t, struct FaceLandmarkerResultC*);
typedef void (*MpCloseResultFn)(struct FaceLandmarkerResultC*);
typedef int (*MpCloseFn)(void*);
typedef int (*MpImageCreateFn)(int, int, int, const uint8_t*, int, void**, char**);
typedef void (*MpImageFreeFn)(void*);

static void* g_dylib = NULL;
static MpCreateFn g_create = NULL;
static MpDetectVideoFn g_detect_video = NULL;
static MpCloseResultFn g_close_result = NULL;
static MpCloseFn g_close = NULL;
static MpImageCreateFn g_image_create = NULL;
static MpImageFreeFn g_image_free = NULL;
static int g_delegate = 0;

void cmp_set_delegate(int delegate) { g_delegate = delegate; }

int cmp_load_library(const char* dylib_path) {
    if (g_dylib) return 0;
    g_dylib = dlopen(dylib_path, RTLD_NOW | RTLD_LOCAL);
    if (!g_dylib) return -1;
    g_create = (MpCreateFn)dlsym(g_dylib, "MpFaceLandmarkerCreate");
    g_detect_video = (MpDetectVideoFn)dlsym(g_dylib, "MpFaceLandmarkerDetectForVideo");
    g_close_result = (MpCloseResultFn)dlsym(g_dylib, "MpFaceLandmarkerCloseResult");
    g_close = (MpCloseFn)dlsym(g_dylib, "MpFaceLandmarkerClose");
    g_image_create = (MpImageCreateFn)dlsym(g_dylib, "MpImageCreateFromUint8Data");
    g_image_free = (MpImageFreeFn)dlsym(g_dylib, "MpImageFree"); // optional
    if (!g_create || !g_detect_video || !g_close_result || !g_close || !g_image_create) {
        return -2;
    }
    return 0;
}

MPFaceLandmarkerHandle cmp_face_landmarker_create(const char* model_path, int* out_status) {
    if (!g_dylib) { *out_status = -1; return NULL; }

    struct FaceLandmarkerOptionsC opts;
    memset(&opts, 0, sizeof(opts));
    opts.base_options.model_asset_path = model_path;
    opts.base_options.delegate = g_delegate;
    opts.running_mode = RUNNING_MODE_VIDEO;
    opts.num_faces = 1;
    opts.min_face_detection_confidence = 0.5f;
    opts.min_face_presence_confidence = 0.5f;
    opts.min_tracking_confidence = 0.5f;
    opts.output_face_blendshapes = true;
    opts.output_facial_transformation_matrixes = true;

    void* handle = NULL;
    *out_status = g_create(&opts, &handle);
    return (MPFaceLandmarkerHandle)handle;
}

void cmp_face_landmarker_close(MPFaceLandmarkerHandle handle) {
    if (handle && g_close) g_close(handle);
}

int cmp_face_landmarker_detect_video(
    MPFaceLandmarkerHandle handle,
    const uint8_t* rgb_data,
    int width,
    int height,
    int64_t timestamp_ms,
    MPFaceLandmarkerResult* out_result
) {
    memset(out_result, 0, sizeof(MPFaceLandmarkerResult));
    if (!handle || !g_detect_video) return -1;

    void* image = NULL;
    char* error_msg = NULL;
    int img_status = g_image_create(IMAGE_FORMAT_SRGB, width, height, rgb_data,
                                    width * height * 3, &image, &error_msg);
    if (error_msg) free(error_msg);
    if (img_status != 0 || !image) return -2;

    // Newer 0.10.x builds put has_region_of_interest + a NormalizedRect
    // before rotation_degrees; a short struct makes MediaPipe read stack
    // garbage as the rotation (-> INVALID_ARGUMENT). A zeroed, oversized
    // block is valid for every layout: no ROI, rotation 0.
    union { struct ImageProcessingOptionsC opts; unsigned char pad[128]; } ipo_block;
    memset(&ipo_block, 0, sizeof(ipo_block));
    struct ImageProcessingOptionsC* ipo = &ipo_block.opts;
    struct FaceLandmarkerResultC result_c;
    memset(&result_c, 0, sizeof(result_c));

    int status = g_detect_video(handle, image, ipo, timestamp_ms, &result_c);
    if (g_image_free) g_image_free(image);
    if (status != 0) {
        g_close_result(&result_c);
        return status;
    }

    if (result_c.face_landmarks_count > 0 && result_c.face_landmarks) {
        struct NormalizedLandmarksC* face = &result_c.face_landmarks[0];
        int count = (int)face->landmarks_count;
        if (count > 0 && face->landmarks) {
            out_result->landmarks = (float*)malloc((size_t)count * 3 * sizeof(float));
            if (out_result->landmarks) {
                out_result->landmark_count = count;
                for (int i = 0; i < count; i++) {
                    out_result->landmarks[i * 3 + 0] = face->landmarks[i].x;
                    out_result->landmarks[i * 3 + 1] = face->landmarks[i].y;
                    out_result->landmarks[i * 3 + 2] = face->landmarks[i].z;
                }
            }
        }
    }

    if (result_c.facial_transformation_matrixes_count > 0 && result_c.facial_transformation_matrixes) {
        struct MatrixC* mtx = &result_c.facial_transformation_matrixes[0];
        if (mtx->data && mtx->rows == 4 && mtx->cols == 4) {
            out_result->has_transform = 1;
            for (int i = 0; i < 16; i++) out_result->transform[i] = mtx->data[i];
        }
    }

    if (result_c.face_blendshapes_count > 0 && result_c.face_blendshapes) {
        struct CategoriesC* cats = &result_c.face_blendshapes[0];
        int n = (int)cats->categories_count;
        if (n > CMP_MAX_BLENDSHAPES) n = CMP_MAX_BLENDSHAPES;
        for (int i = 0; i < n && cats->categories; i++) {
            out_result->blendshape_scores[i] = cats->categories[i].score;
            const char* name = cats->categories[i].category_name;
            if (name) {
                strncpy(out_result->blendshape_names[i], name, CMP_NAME_LEN - 1);
                out_result->blendshape_names[i][CMP_NAME_LEN - 1] = '\0';
            }
        }
        out_result->blendshape_count = n;
    }

    out_result->success = 1;
    g_close_result(&result_c);
    return 0;
}

void cmp_face_landmarker_free_result(MPFaceLandmarkerResult* result) {
    if (result->landmarks) {
        free(result->landmarks);
        result->landmarks = NULL;
    }
    result->landmark_count = 0;
}
