#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <zlib.h>

static inline uint16_t ReadU16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static inline uint32_t ReadU32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static NSData *ExtractDylibFromZip(NSData *zipData, NSString **outFilename) {
    if (!zipData || zipData.length < 22) return nil;
    const uint8_t *bytes = (const uint8_t *)zipData.bytes;
    NSUInteger len = zipData.length;

    NSInteger eocd = -1;
    NSInteger minOffset = (len > 65557) ? (NSInteger)(len - 65557) : 0;
    for (NSInteger i = (NSInteger)len - 22; i >= minOffset; i--) {
        if (bytes[i] == 0x50 && bytes[i+1] == 0x4B && bytes[i+2] == 0x05 && bytes[i+3] == 0x06) {
            eocd = i;
            break;
        }
    }
    if (eocd < 0) return nil;

    uint16_t totalEntries = ReadU16(bytes + eocd + 10);
    uint32_t cdOffset = ReadU32(bytes + eocd + 16);
    if ((NSUInteger)cdOffset >= len) return nil;

    NSUInteger pos = cdOffset;
    NSData *fallbackData = nil;
    NSString *fallbackName = nil;

    for (uint16_t idx = 0; idx < totalEntries; idx++) {
        if (pos + 46 > len) break;
        if (ReadU32(bytes + pos) != 0x02014b50) break;

        uint16_t method = ReadU16(bytes + pos + 10);
        uint32_t compSize = ReadU32(bytes + pos + 20);
        uint16_t nameLen = ReadU16(bytes + pos + 28);
        uint16_t extraLen = ReadU16(bytes + pos + 30);
        uint16_t commentLen = ReadU16(bytes + pos + 32);
        uint32_t localOffset = ReadU32(bytes + pos + 42);

        if (pos + 46 + nameLen > len) break;
        NSString *name = [[NSString alloc] initWithBytes:bytes + pos + 46 length:nameLen encoding:NSUTF8StringEncoding];
        pos += 46 + nameLen + extraLen + commentLen;

        if (!name || [name hasSuffix:@"/"]) continue;
        if ((NSUInteger)localOffset + 30 > len) continue;
        if (ReadU32(bytes + localOffset) != 0x04034b50) continue;

        uint16_t lfhNameLen = ReadU16(bytes + localOffset + 26);
        uint16_t lfhExtraLen = ReadU16(bytes + localOffset + 28);
        NSUInteger dataOffset = (NSUInteger)localOffset + 30 + lfhNameLen + lfhExtraLen;
        if (dataOffset + compSize > len) continue;

        NSData *extracted = nil;
        if (method == 0) {
            extracted = [NSData dataWithBytes:bytes + dataOffset length:compSize];
        } else if (method == 8) {
            z_stream strm;
            memset(&strm, 0, sizeof(strm));
            strm.next_in = (Bytef *)(bytes + dataOffset);
            strm.avail_in = (uInt)compSize;
            if (inflateInit2(&strm, -MAX_WBITS) == Z_OK) {
                NSMutableData *outData = [NSMutableData data];
                uint8_t buf[65536];
                int status = Z_OK;
                do {
                    strm.next_out = buf;
                    strm.avail_out = sizeof(buf);
                    status = inflate(&strm, Z_NO_FLUSH);
                    NSUInteger have = sizeof(buf) - strm.avail_out;
                    if (have > 0) [outData appendBytes:buf length:have];
                } while (status == Z_OK);
                inflateEnd(&strm);
                if (status == Z_STREAM_END) {
                    extracted = [outData copy];
                }
            }
        }

        if (extracted) {
            NSString *baseName = [name lastPathComponent];
            if ([baseName.lowercaseString hasSuffix:@".dylib"]) {
                if (outFilename) *outFilename = baseName;
                return extracted;
            }
            if (!fallbackData) {
                fallbackData = extracted;
                fallbackName = baseName;
            }
        }
    }

    if (fallbackData && outFilename) *outFilename = fallbackName;
    return fallbackData;
}

@interface BuilderViewController : UIViewController <UIDocumentPickerDelegate>
@property (nonatomic, strong) UITextView *codeView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIButton *buildBtn;
@property (nonatomic, assign) BOOL isBuilding;
@property (nonatomic, copy) NSString *defaultBranch;
@end

@implementation BuilderViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:1.0];
    self.defaultBranch = @"main";

    [self setupUI];
    [self setupNotifications];
    [self loadInitialCode];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)setupUI {
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;

    // Top Bar
    UIView *topBar = [[UIView alloc] init];
    topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:topBar];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = @"DylibBuilder";
    titleLabel.textColor = [UIColor whiteColor];
    titleLabel.font = [UIFont boldSystemFontOfSize:20];
    [topBar addSubview:titleLabel];

    UIButton *pullBtn = [self makeTopButton:@"GitHub" color:[UIColor colorWithRed:0.16 green:0.20 blue:0.27 alpha:1.0]];
    [pullBtn addTarget:self action:@selector(pullFromGitHub) forControlEvents:UIControlEventTouchUpInside];
    [topBar addSubview:pullBtn];

    UIButton *importBtn = [self makeTopButton:@"Файл" color:[UIColor colorWithRed:0.16 green:0.20 blue:0.27 alpha:1.0]];
    [importBtn addTarget:self action:@selector(importFileTapped) forControlEvents:UIControlEventTouchUpInside];
    [topBar addSubview:importBtn];

    UIButton *settingsBtn = [self makeTopButton:@"⚙︎" color:[UIColor colorWithRed:0.16 green:0.20 blue:0.27 alpha:1.0]];
    [settingsBtn addTarget:self action:@selector(openSettings) forControlEvents:UIControlEventTouchUpInside];
    [topBar addSubview:settingsBtn];

    // Status Bar
    UIView *statusBox = [[UIView alloc] init];
    statusBox.translatesAutoresizingMaskIntoConstraints = NO;
    statusBox.backgroundColor = [UIColor colorWithRed:0.10 green:0.12 blue:0.16 alpha:1.0];
    statusBox.layer.cornerRadius = 10;
    [self.view addSubview:statusBox];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.color = [UIColor colorWithRed:0.25 green:0.78 blue:0.45 alpha:1.0];
    self.spinner.hidesWhenStopped = YES;
    [statusBox addSubview:self.spinner];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.text = @"Готов к сборке (настрой ⚙︎ при первом запуске)";
    self.statusLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.statusLabel.numberOfLines = 2;
    [statusBox addSubview:self.statusLabel];

    // Code Editor
    self.codeView = [[UITextView alloc] init];
    self.codeView.translatesAutoresizingMaskIntoConstraints = NO;
    self.codeView.backgroundColor = [UIColor colorWithRed:0.09 green:0.10 blue:0.13 alpha:1.0];
    self.codeView.textColor = [UIColor colorWithRed:0.90 green:0.93 blue:0.97 alpha:1.0];
    self.codeView.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.codeView.layer.cornerRadius = 12;
    self.codeView.layer.borderWidth = 1.0;
    self.codeView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
    self.codeView.autocorrectionType = UITextAutocorrectionTypeNo;
    self.codeView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.codeView.spellCheckingType = UITextSpellCheckingTypeNo;
    self.codeView.smartQuotesType = UITextSmartQuotesTypeNo;
    self.codeView.smartDashesType = UITextSmartDashesTypeNo;
    self.codeView.keyboardAppearance = UIKeyboardAppearanceDark;
    self.codeView.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8);
    self.codeView.inputAccessoryView = [self makeKeyboardToolbar];
    [self.view addSubview:self.codeView];

    // Bottom Buttons
    self.buildBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.buildBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self.buildBtn setTitle:@"Собрать .dylib" forState:UIControlStateNormal];
    [self.buildBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.buildBtn.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    self.buildBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.58 blue:0.30 alpha:1.0];
    self.buildBtn.layer.cornerRadius = 12;
    [self.buildBtn addTarget:self action:@selector(buildTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.buildBtn];

    UIButton *filesBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    filesBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [filesBtn setTitle:@"Готовые" forState:UIControlStateNormal];
    [filesBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    filesBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    filesBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.22 blue:0.29 alpha:1.0];
    filesBtn.layer.cornerRadius = 12;
    [filesBtn addTarget:self action:@selector(showSavedDylibs) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:filesBtn];

    [NSLayoutConstraint activateConstraints:@[
        [topBar.topAnchor constraintEqualToAnchor:safe.topAnchor constant:6],
        [topBar.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [topBar.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [topBar.heightAnchor constraintEqualToConstant:40],

        [titleLabel.leadingAnchor constraintEqualToAnchor:topBar.leadingAnchor],
        [titleLabel.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],

        [settingsBtn.trailingAnchor constraintEqualToAnchor:topBar.trailingAnchor],
        [settingsBtn.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],
        [settingsBtn.widthAnchor constraintEqualToConstant:38],
        [settingsBtn.heightAnchor constraintEqualToConstant:34],

        [importBtn.trailingAnchor constraintEqualToAnchor:settingsBtn.leadingAnchor constant:-6],
        [importBtn.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],
        [importBtn.heightAnchor constraintEqualToConstant:34],

        [pullBtn.trailingAnchor constraintEqualToAnchor:importBtn.leadingAnchor constant:-6],
        [pullBtn.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],
        [pullBtn.heightAnchor constraintEqualToConstant:34],

        [statusBox.topAnchor constraintEqualToAnchor:topBar.bottomAnchor constant:8],
        [statusBox.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [statusBox.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [statusBox.heightAnchor constraintGreaterThanOrEqualToConstant:38],

        [self.spinner.leadingAnchor constraintEqualToAnchor:statusBox.leadingAnchor constant:10],
        [self.spinner.centerYAnchor constraintEqualToAnchor:statusBox.centerYAnchor],

        [self.statusLabel.leadingAnchor constraintEqualToAnchor:statusBox.leadingAnchor constant:36],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:statusBox.trailingAnchor constant:-10],
        [self.statusLabel.topAnchor constraintEqualToAnchor:statusBox.topAnchor constant:8],
        [self.statusLabel.bottomAnchor constraintEqualToAnchor:statusBox.bottomAnchor constant:-8],

        [self.codeView.topAnchor constraintEqualToAnchor:statusBox.bottomAnchor constant:8],
        [self.codeView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [self.codeView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [self.codeView.bottomAnchor constraintEqualToAnchor:self.buildBtn.topAnchor constant:-10],

        [self.buildBtn.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [self.buildBtn.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10],
        [self.buildBtn.heightAnchor constraintEqualToConstant:48],

        [filesBtn.leadingAnchor constraintEqualToAnchor:self.buildBtn.trailingAnchor constant:8],
        [filesBtn.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [filesBtn.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10],
        [filesBtn.heightAnchor constraintEqualToConstant:48],
        [filesBtn.widthAnchor constraintEqualToConstant:105]
    ]];
}

- (UIButton *)makeTopButton:(NSString *)title color:(UIColor *)bg {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    btn.backgroundColor = bg;
    btn.layer.cornerRadius = 8;
    btn.contentEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 10);
    return btn;
}

- (UIToolbar *)makeKeyboardToolbar {
    UIToolbar *tb = [[UIToolbar alloc] init];
    tb.barStyle = UIBarStyleBlack;
    [tb sizeToFit];

    UIBarButtonItem *qBtn = [[UIBarButtonItem alloc] initWithTitle:@"\"" style:UIBarButtonItemStylePlain target:self action:@selector(insertQuote)];
    UIBarButtonItem *atBtn = [[UIBarButtonItem alloc] initWithTitle:@"@\"\"" style:UIBarButtonItemStylePlain target:self action:@selector(insertObjCString)];
    UIBarButtonItem *semiBtn = [[UIBarButtonItem alloc] initWithTitle:@";" style:UIBarButtonItemStylePlain target:self action:@selector(insertSemicolon)];
    UIBarButtonItem *pasteBtn = [[UIBarButtonItem alloc] initWithTitle:@"Вставить" style:UIBarButtonItemStylePlain target:self action:@selector(pasteIntoEditor)];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *doneBtn = [[UIBarButtonItem alloc] initWithTitle:@"Скрыть" style:UIBarButtonItemStyleDone target:self action:@selector(dismissKeyboard)];
    tb.items = @[qBtn, atBtn, semiBtn, pasteBtn, flex, doneBtn];
    return tb;
}

- (void)insertQuote { [self.codeView insertText:@"\""]; }
- (void)insertObjCString { [self.codeView insertText:@"@\"\""]; }
- (void)insertSemicolon { [self.codeView insertText:@";"]; }
- (void)dismissKeyboard { [self.codeView resignFirstResponder]; }

- (void)pasteIntoEditor {
    NSString *clip = [UIPasteboard generalPasteboard].string;
    if (clip.length > 0) {
        self.codeView.text = clip;
        [self setStatus:@"Код вставлен из буфера обмена" busy:NO];
    }
}

- (void)setupNotifications {
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(kbWillShow:) name:UIKeyboardWillShowNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(kbWillHide:) name:UIKeyboardWillHideNotification object:nil];
}

- (void)kbWillShow:(NSNotification *)n {
    CGRect kbFrame = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    UIEdgeInsets insets = UIEdgeInsetsMake(0, 0, kbFrame.size.height - 60, 0);
    self.codeView.contentInset = insets;
    self.codeView.scrollIndicatorInsets = insets;
}

- (void)kbWillHide:(NSNotification *)n {
    self.codeView.contentInset = UIEdgeInsetsZero;
    self.codeView.scrollIndicatorInsets = UIEdgeInsetsZero;
}

- (void)loadInitialCode {
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"last_code"];
    if (saved.length > 0) {
        self.codeView.text = saved;
    } else {
        self.codeView.text =
            @"#import <Foundation/Foundation.h>\n"
            @"#import <UIKit/UIKit.h>\n\n"
            @"__attribute__((constructor))\n"
            @"static void InitTweak(void) {\n"
            @"    NSLog(@\"Tweak loaded!\");\n"
            @"}\n";
    }
}

- (void)setStatus:(NSString *)text busy:(BOOL)busy {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusLabel.text = text;
        if (busy) {
            [self.spinner startAnimating];
        } else {
            [self.spinner stopAnimating];
        }
    });
}

- (void)showAlert:(NSString *)title msg:(NSString *)msg {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    });
}

#pragma mark - Settings

- (NSString *)savedRepo { return [[NSUserDefaults standardUserDefaults] stringForKey:@"gh_repo"] ?: @""; }
- (NSString *)savedFile { return [[NSUserDefaults standardUserDefaults] stringForKey:@"gh_file"] ?: @"BerserkLang.m"; }
- (NSString *)savedToken { return [[NSUserDefaults standardUserDefaults] stringForKey:@"gh_token"] ?: @""; }

- (void)openSettings {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Настройки GitHub"
                                                              message:@"Укажи репозиторий-сборщик (где лежит build.yml) и Personal Access Token"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"username/BerserkDiscord";
        tf.text = [self savedRepo];
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"BerserkLang.m";
        tf.text = [self savedFile];
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"ghp_... (токен с правом repo)";
        tf.text = [self savedToken];
        tf.secureTextEntry = YES;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];

    [ac addAction:[UIAlertAction actionWithTitle:@"Отмена" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Сохранить" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *repo = [ac.textFields[0].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *file = [ac.textFields[1].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *tok  = [ac.textFields[2].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (file.length == 0) file = @"BerserkLang.m";

        [[NSUserDefaults standardUserDefaults] setObject:repo forKey:@"gh_repo"];
        [[NSUserDefaults standardUserDefaults] setObject:file forKey:@"gh_file"];
        [[NSUserDefaults standardUserDefaults] setObject:tok  forKey:@"gh_token"];
        [self setStatus:@"Настройки сохранены" busy:NO];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - Import & Saved Files

- (void)importFileTapped {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem]];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL accessed = [url startAccessingSecurityScopedResource];
    NSError *err = nil;
    NSString *content = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:&err];
    if (accessed) [url stopAccessingSecurityScopedResource];
    if (content) {
        self.codeView.text = content;
        [[NSUserDefaults standardUserDefaults] setObject:content forKey:@"last_code"];
        [self setStatus:[NSString stringWithFormat:@"Загружен файл: %@", url.lastPathComponent] busy:NO];
    } else {
        [self showAlert:@"Ошибка чтения" msg:err.localizedDescription ?: @"Не удалось прочитать файл"];
    }
}

- (NSString *)docsDir {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

- (void)shareFileAtURL:(NSURL *)url {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
        share.popoverPresentationController.sourceView = self.view;
        share.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height - 60, 1, 1);
        [self presentViewController:share animated:YES completion:nil];
    });
}

- (void)showSavedDylibs {
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[self docsDir] error:nil];
    NSMutableArray *dylibs = [NSMutableArray array];
    for (NSString *f in files) {
        if ([f.lowercaseString hasSuffix:@".dylib"]) [dylibs addObject:f];
    }
    if (dylibs.count == 0) {
        [self showAlert:@"Пусто" msg:@"Собранных .dylib файлов пока нет."];
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Готовые .dylib" message:@"Выбери файл, чтобы отправить в ESign / Файлы" preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *name in dylibs) {
        [sheet addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSURL *fileURL = [NSURL fileURLWithPath:[[self docsDir] stringByAppendingPathComponent:name]];
            [self shareFileAtURL:fileURL];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Отмена" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - GitHub API Helpers

- (NSMutableURLRequest *)ghRequest:(NSString *)urlStr method:(NSString *)method body:(NSDictionary *)body {
    NSURL *url = [NSURL URLWithString:urlStr];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:30];
    req.HTTPMethod = method;
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"2022-11-28" forHTTPHeaderField:@"X-GitHub-Api-Version"];
    [req setValue:@"DylibBuilder-iOS" forHTTPHeaderField:@"User-Agent"];
    NSString *tok = [self savedToken];
    if (tok.length > 0) {
        [req setValue:[NSString stringWithFormat:@"Bearer %@", tok] forHTTPHeaderField:@"Authorization"];
    }
    if (body) {
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    }
    return req;
}

- (void)ghJSON:(NSMutableURLRequest *)req completion:(void (^)(NSInteger code, id json, NSError *err))done {
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        done(code, json, err);
    }] resume];
}

- (BOOL)validateConfig {
    if ([self savedRepo].length == 0 || ![[self savedRepo] containsString:@"/"] || [self savedToken].length == 0) {
        [self openSettings];
        return NO;
    }
    return YES;
}

- (void)pullFromGitHub {
    if (![self validateConfig]) return;
    [self setStatus:@"Загрузка файла с GitHub..." busy:YES];
    NSString *repo = [self savedRepo];
    NSString *filePath = [[self savedFile] stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]];
    NSString *url = [NSString stringWithFormat:@"https://api.github.com/repos/%@/contents/%@", repo, filePath];

    [self ghJSON:[self ghRequest:url method:@"GET" body:nil] completion:^(NSInteger code, id json, NSError *err) {
        if (err || code != 200 || ![json isKindOfClass:[NSDictionary class]]) {
            NSString *msg = [json isKindOfClass:[NSDictionary class]] ? (json[@"message"] ?: @"Ошибка") : (err.localizedDescription ?: @"Ошибка сети");
            [self setStatus:[NSString stringWithFormat:@"Ошибка (%ld): %@", (long)code, msg] busy:NO];
            return;
        }
        NSString *b64 = json[@"content"];
        NSData *raw = b64 ? [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
        NSString *text = raw ? [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (text) {
                self.codeView.text = text;
                [[NSUserDefaults standardUserDefaults] setObject:text forKey:@"last_code"];
                [self setStatus:[NSString stringWithFormat:@"Загружено: %@", [self savedFile]] busy:NO];
            } else {
                [self setStatus:@"Не удалось декодировать файл" busy:NO];
            }
        });
    }];
}

#pragma mark - Build Pipeline

- (void)finishBuildWithError:(NSString *)msg logURL:(NSString *)logURL {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isBuilding = NO;
        self.buildBtn.enabled = YES;
        self.buildBtn.alpha = 1.0;
        [self setStatus:msg busy:NO];
        if (logURL.length > 0) {
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Ошибка сборки" message:msg preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"Открыть лог в Safari" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                [[UIApplication sharedApplication] openURL:[NSURL URLWithString:logURL] options:@{} completionHandler:nil];
            }]];
            [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:ac animated:YES completion:nil];
        }
    });
}

- (void)buildTapped {
    if (self.isBuilding) return;
    if (![self validateConfig]) return;

    [self dismissKeyboard];
    NSString *code = self.codeView.text ?: @"";
    if (code.length == 0) {
        [self showAlert:@"Пусто" msg:@"Вставь Objective-C код в редактор"];
        return;
    }

    [[NSUserDefaults standardUserDefaults] setObject:code forKey:@"last_code"];
    self.isBuilding = YES;
    self.buildBtn.enabled = NO;
    self.buildBtn.alpha = 0.6;

    NSString *repo = [self savedRepo];
    NSString *filePath = [[self savedFile] stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]];
    [self setStatus:@"Проверяем репозиторий..." busy:YES];

    NSString *repoURL = [NSString stringWithFormat:@"https://api.github.com/repos/%@", repo];
    [self ghJSON:[self ghRequest:repoURL method:@"GET" body:nil] completion:^(NSInteger rCode, id rJson, NSError *rErr) {
        if (rErr || rCode != 200 || ![rJson isKindOfClass:[NSDictionary class]]) {
            NSString *m = [rJson isKindOfClass:[NSDictionary class]] ? (rJson[@"message"] ?: @"Неверный репозиторий или токен") : rErr.localizedDescription;
            [self finishBuildWithError:[NSString stringWithFormat:@"Ошибка (%ld): %@", (long)rCode, m] logURL:nil];
            return;
        }
        self.defaultBranch = rJson[@"default_branch"] ?: @"main";

        // Get latest run id before committing
        NSString *runsURL = [NSString stringWithFormat:@"https://api.github.com/repos/%@/actions/runs?per_page=1", repo];
        [self ghJSON:[self ghRequest:runsURL method:@"GET" body:nil] completion:^(NSInteger runCode, id runJson, NSError *runErr) {
            long long prevRunId = 0;
            if ([runJson isKindOfClass:[NSDictionary class]]) {
                NSArray *runs = runJson[@"workflow_runs"];
                if (runs.count > 0) prevRunId = [runs[0][@"id"] longLongValue];
            }

            // Get existing file SHA
            NSString *fileURL = [NSString stringWithFormat:@"https://api.github.com/repos/%@/contents/%@", repo, filePath];
            [self ghJSON:[self ghRequest:fileURL method:@"GET" body:nil] completion:^(NSInteger fCode, id fJson, NSError *fErr) {
                NSString *existingSHA = (fCode == 200 && [fJson isKindOfClass:[NSDictionary class]]) ? fJson[@"sha"] : nil;

                [self setStatus:@"Отправляем код на GitHub..." busy:YES];
                NSString *b64 = [[code dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
                NSMutableDictionary *putBody = [@{
                    @"message": @"Compile from DylibBuilder iOS",
                    @"content": b64
                } mutableCopy];
                if (existingSHA) putBody[@"sha"] = existingSHA;

                [self ghJSON:[self ghRequest:fileURL method:@"PUT" body:putBody] completion:^(NSInteger pCode, id pJson, NSError *pErr) {
                    if (pErr || (pCode != 200 && pCode != 201) || ![pJson isKindOfClass:[NSDictionary class]]) {
                        NSString *m = [pJson isKindOfClass:[NSDictionary class]] ? (pJson[@"message"] ?: @"Ошибка загрузки") : pErr.localizedDescription;
                        [self finishBuildWithError:[NSString stringWithFormat:@"Ошибка отправки (%ld): %@", (long)pCode, m] logURL:nil];
                        return;
                    }
                    NSString *commitSHA = pJson[@"commit"][@"sha"];
                    [self setStatus:@"Ждём запуск компиляции..." busy:YES];
                    [self pollForRunWithRepo:repo commitSHA:commitSHA prevRunId:prevRunId dispatched:NO attempt:0];
                }];
            }];
        }];
    }];
}

- (void)pollForRunWithRepo:(NSString *)repo commitSHA:(NSString *)commitSHA prevRunId:(long long)prevRunId dispatched:(BOOL)dispatched attempt:(int)attempt {
    if (attempt > 80) {
        [self finishBuildWithError:@"Превышено время ожидания сборки" logURL:nil];
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *runsURL = [NSString stringWithFormat:@"https://api.github.com/repos/%@/actions/runs?per_page=5", repo];
        [self ghJSON:[self ghRequest:runsURL method:@"GET" body:nil] completion:^(NSInteger code, id json, NSError *err) {
            if (!err && code == 200 && [json isKindOfClass:[NSDictionary class]]) {
                NSArray *runs = json[@"workflow_runs"];
                NSDictionary *targetRun = nil;

                for (NSDictionary *r in runs) {
                    long long rid = [r[@"id"] longLongValue];
                    NSString *sha = r[@"head_sha"];
                    if ((commitSHA && [sha isEqualToString:commitSHA] && rid > prevRunId) || (dispatched && rid > prevRunId)) {
                        targetRun = r;
                        break;
                    }
                }

                if (!targetRun && !dispatched && attempt >= 3) {
                    // Code didn't change from last commit -> trigger workflow_dispatch manually
                    NSString *dispURL = [NSString stringWithFormat:@"https://api.github.com/repos/%@/actions/workflows/build.yml/dispatches", repo];
                    [self ghJSON:[self ghRequest:dispURL method:@"POST" body:@{@"ref": self.defaultBranch ?: @"main"}] completion:^(NSInteger dc, id dj, NSError *de) {
                        [self pollForRunWithRepo:repo commitSHA:commitSHA prevRunId:prevRunId dispatched:YES attempt:attempt + 1];
                    }];
                    return;
                }

                if (targetRun) {
                    NSString *status = targetRun[@"status"];
                    NSString *conclusion = [targetRun[@"conclusion"] isKindOfClass:[NSString class]] ? targetRun[@"conclusion"] : nil;
                    long long runId = [targetRun[@"id"] longLongValue];
                    NSString *htmlURL = targetRun[@"html_url"];

                    if ([status isEqualToString:@"completed"]) {
                        if ([conclusion isEqualToString:@"success"]) {
                            [self setStatus:@"Скачиваем и распаковываем .dylib..." busy:YES];
                            [self downloadArtifactForRepo:repo runId:runId];
                        } else {
                            [self finishBuildWithError:[NSString stringWithFormat:@"Сборка завершилась с ошибкой (%@). Проверь код.", conclusion ?: @"failed"] logURL:htmlURL];
                        }
                        return;
                    } else if ([status isEqualToString:@"in_progress"]) {
                        [self setStatus:@"Компиляция на сервере..." busy:YES];
                    } else {
                        [self setStatus:@"В очереди на запуск..." busy:YES];
                    }
                }
            }
            [self pollForRunWithRepo:repo commitSHA:commitSHA prevRunId:prevRunId dispatched:dispatched attempt:attempt + 1];
        }];
    });
}

- (void)downloadArtifactForRepo:(NSString *)repo runId:(long long)runId {
    NSString *artURL = [NSString stringWithFormat:@"https://api.github.com/repos/%@/actions/runs/%lld/artifacts", repo, runId];
    [self ghJSON:[self ghRequest:artURL method:@"GET" body:nil] completion:^(NSInteger code, id json, NSError *err) {
        if (err || code != 200 || ![json isKindOfClass:[NSDictionary class]]) {
            [self finishBuildWithError:@"Не удалось получить список артефактов" logURL:nil];
            return;
        }
        NSArray *arts = json[@"artifacts"];
        if (arts.count == 0) {
            [self finishBuildWithError:@"Артефакт не найден в сборке" logURL:nil];
            return;
        }
        long long artId = [arts[0][@"id"] longLongValue];
        NSString *zipURL = [NSString stringWithFormat:@"https://api.github.com/repos/%@/actions/artifacts/%lld/zip", repo, artId];

        [[[NSURLSession sharedSession] dataTaskWithRequest:[self ghRequest:zipURL method:@"GET" body:nil] completionHandler:^(NSData *data, NSURLResponse *resp, NSError *dlErr) {
            if (dlErr || !data || data.length < 30) {
                [self finishBuildWithError:@"Ошибка скачивания архива с .dylib" logURL:nil];
                return;
            }
            NSString *dylibName = nil;
            NSData *dylibData = ExtractDylibFromZip(data, &dylibName);
            if (!dylibData) {
                [self finishBuildWithError:@"Не удалось распаковать .dylib из архива" logURL:nil];
                return;
            }
            if (dylibName.length == 0) dylibName = @"Output.dylib";

            NSString *savePath = [[self docsDir] stringByAppendingPathComponent:dylibName];
            [dylibData writeToFile:savePath atomically:YES];
            NSURL *fileURL = [NSURL fileURLWithPath:savePath];

            dispatch_async(dispatch_get_main_queue(), ^{
                self.isBuilding = NO;
                self.buildBtn.enabled = YES;
                self.buildBtn.alpha = 1.0;
                [self setStatus:[NSString stringWithFormat:@"Готово! %@ (%lu КБ)", dylibName, (unsigned long)(dylibData.length / 1024)] busy:NO];
                [self shareFileAtURL:fileURL];
            });
        }] resume];
    }];
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[BuilderViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
