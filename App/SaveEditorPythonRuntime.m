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

BOOL GarlicEditorPythonAvailable(void) {
#if GARLIC_PYTHON_RUNTIME
    return YES;
#else
    return NO;
#endif
}

// Fixed diagnostic code, no file paths, credentials, network or save data.
NSInteger GarlicEditorPythonSelfTest(void) {
#if GARLIC_PYTHON_RUNTIME
    if (!GarlicEditorPythonInitialize(NULL)) return 2;
    PyGILState_STATE gil = PyGILState_Ensure();
    PyObject *scope = PyDict_New();
    PyObject *result = NULL;
    if (scope && PyDict_SetItemString(scope, "__builtins__", PyEval_GetBuiltins()) == 0) {
        result = PyRun_String(
            "import sys, ssl, hashlib, socket, sqlite3, zlib, bz2, lzma, ctypes\n"
            "assert sys.version_info[:2] == (3, 13)\n"
            "data = b'GarlicTransfer runtime check'\n"
            "assert zlib.decompress(zlib.compress(data)) == data\n"
            "assert bz2.decompress(bz2.compress(data)) == data\n"
            "assert lzma.decompress(lzma.compress(data)) == data\n"
            "assert hashlib.sha256(b'abc').hexdigest() == "
            "'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'\n"
            "ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)\n"
            "with socket.socket(socket.AF_INET, socket.SOCK_STREAM): pass\n"
            "db = sqlite3.connect(':memory:')\n"
            "try: assert db.execute('select 42').fetchone() == (42,)\n"
            "finally: db.close()\n"
            "assert ctypes.sizeof(ctypes.c_void_p) == 8\n",
            Py_file_input, scope, scope);
    }
    NSInteger code = result ? 0 : 3;
    Py_XDECREF(result);
    Py_XDECREF(scope);
    PyErr_Clear(); // Do not print Python exceptions with app-container paths.
    PyGILState_Release(gil);
    return code;
#else
    return 1;
#endif
}
