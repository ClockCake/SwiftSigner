#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// P12 证书 X.509 元数据解析结果
@interface ZSignP12Info : NSObject
/// 证书主体通用名称（Subject Common Name）
@property (nonatomic, copy) NSString *subjectCN;
/// 证书序列号（十六进制字符串）
@property (nonatomic, copy) NSString *serialNumber;
/// 证书生效时间（X.509 NotBefore）
@property (nonatomic, strong) NSDate *notBefore;
/// 证书过期时间（X.509 NotAfter）
@property (nonatomic, strong) NSDate *notAfter;
/// 用于与描述文件的 DeveloperCertificates 逐字节匹配的叶证书
@property (nonatomic, copy) NSData *certificateDER;
@end

/// zsign C++ 核心引擎与 OpenSSL 证书解析桥接层
@interface ZSignBridge : NSObject

/// 对已解压的 .app 目录执行 Mach-O / Framework / Extension 原生重签名（基础接口）
+ (BOOL)signAppAtPath:(NSString *)appPath
              p12Path:(NSString *)p12Path
          p12Password:(NSString *)password
        provisionPath:(NSString *)provisionPath
             bundleID:(nullable NSString *)bundleID
           bundleName:(nullable NSString *)bundleName
        bundleVersion:(nullable NSString *)bundleVersion
            dylibPath:(nullable NSString *)dylibPath
                error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(signApp(atPath:p12Path:p12Password:provisionPath:bundleID:bundleName:bundleVersion:dylibPath:));

/// 对已解压的 .app 目录执行重签名（支持清理 Watch / PlugIns、开启文件共享、弱注入等完整选项）
+ (BOOL)signAppAtPath:(NSString *)appPath
              p12Path:(NSString *)p12Path
          p12Password:(NSString *)password
        provisionPath:(NSString *)provisionPath
             bundleID:(nullable NSString *)bundleID
           bundleName:(nullable NSString *)bundleName
        bundleVersion:(nullable NSString *)bundleVersion
            dylibPath:(nullable NSString *)dylibPath
       removeWatchApp:(BOOL)removeWatchApp
     removeExtensions:(BOOL)removeExtensions
    enableFileSharing:(BOOL)enableFileSharing
           weakInject:(BOOL)weakInject
     entitlementsPath:(nullable NSString *)entitlementsPath
extensionProvisionPath:(nullable NSString *)extensionProvisionPath
extensionEntitlementsPath:(nullable NSString *)extensionEntitlementsPath
                error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(signApp(atPath:p12Path:p12Password:provisionPath:bundleID:bundleName:bundleVersion:dylibPath:removeWatchApp:removeExtensions:enableFileSharing:weakInject:entitlementsPath:extensionProvisionPath:extensionEntitlementsPath:));

/// 从本地 .p12 文件精确读取 X.509 证书到期时间（NotAfter）
+ (nullable NSDate *)extractP12ExpirationDate:(NSString *)p12Path
                                     password:(NSString *)password
                                        error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(extractP12ExpirationDate(atPath:password:));

/// 从内存 .p12 数据解析完整的 X.509 证书信息（含密码校验与 NotBefore / NotAfter）
+ (nullable ZSignP12Info *)inspectP12Data:(NSData *)p12Data
                                 password:(NSString *)password
                                    error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(inspectP12Data(_:password:));

@end

NS_ASSUME_NONNULL_END
