#import "SaveEditorPythonRuntime.h"

#if GARLIC_PYTHON_RUNTIME
#import <Python/Python.h>
#endif

static BOOL RuntimeFailure(NSError **error, NSString *message) {
    if (error) {
        *error = [NSError errorWithDomain:@"GarlicTransfer.SaveEditorPython"
                                    code:1
                                userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}

#if GARLIC_PYTHON_RUNTIME
static BOOL StatusOK(PyStatus status, NSError **error) {
    if (!PyStatus_Exception(status)) return YES;
    NSString *message = status.err_msg ? [NSString stringWithUTF8String:status.err_msg] : nil;
    return RuntimeFailure(error, message ?: @"Python initialization failed");
}

static PyStatus AddPath(PyConfig *config, NSString *path) {
    wchar_t *wide = Py_DecodeLocale(path.fileSystemRepresentation, NULL);
    if (!wide) return PyStatus_NoMemory();
    PyStatus status = PyWideStringList_Append(&config->module_search_paths, wide);
    PyMem_RawFree(wide);
    return status;
}
#endif

BOOL GarlicEditorPythonInitialize(NSError **error) {
#if GARLIC_PYTHON_RUNTIME
    // One interpreter per app process. Do not finalize or retry a partially
    // initialized interpreter. Call this only on a dedicated editor thread.
    static BOOL attempted = NO;
    static BOOL ready = NO;
    @synchronized (NSBundle.mainBundle) {
        if (attempted) return ready || RuntimeFailure(error, @"Python runtime requires an app restart");
        attempted = YES;
        NSBundle *bundle = NSBundle.mainBundle;
        NSString *home = [bundle.bundlePath stringByAppendingPathComponent:@"python"];
        NSString *library = [home stringByAppendingPathComponent:@"lib/python3.13"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:
              [library stringByAppendingPathComponent:@"encodings/__init__.py"]]) {
            return RuntimeFailure(error, @"Python standard library is missing");
        }
        PyPreConfig pre;
        PyPreConfig_InitIsolatedConfig(&pre);
        pre.utf8_mode = 1;
        if (!StatusOK(Py_PreInitialize(&pre), error)) return NO;
        PyConfig config;
        PyConfig_InitIsolatedConfig(&config);
        config.install_signal_handlers = 0;
        config.write_bytecode = 0;
        config.buffered_stdio = 0;
        config.site_import = 0;
        config.module_search_paths_set = 1;
        PyStatus status = PyConfig_SetBytesString(&config, &config.home, home.fileSystemRepresentation);
        if (!PyStatus_Exception(status))
            status = PyConfig_SetBytesString(&config, &config.executable, bundle.executablePath.fileSystemRepresentation);
        if (!PyStatus_Exception(status))
            status = AddPath(&config, library);
        if (!PyStatus_Exception(status))
            status = AddPath(&config, [library stringByAppendingPathComponent:@"lib-dynload"]);
        if (!PyStatus_Exception(status))
            status = Py_InitializeFromConfig(&config);
        PyConfig_Clear(&config);
        if (!StatusOK(status, error)) return NO;
        PyEval_SaveThread();
        ready = YES;
        return YES;
    }
#else
    return RuntimeFailure(error, @"Python runtime is not included in this build");
#endif
}
