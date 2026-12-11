#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// Initializes only when explicitly invoked. No user or network code is evaluated.
BOOL GarlicEditorPythonInitialize(NSError * _Nullable * _Nullable error);
// Explicit developer diagnostic only. Does not load the Save Garage engine.
BOOL GarlicEditorPythonAvailable(void);
NSInteger GarlicEditorPythonSelfTest(void);
NS_ASSUME_NONNULL_END
