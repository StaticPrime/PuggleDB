import Foundation

// Amazon Redshift's names for the AWS profile pieces it shares with Amazon DynamoDB (Kit/AWS/Profiles). Redshift's
// resolver works with `AWSProfileResolver.Options.redshift`, its defaults, and its keys are kept in `AWSKeyCache.shared`.

typealias RedshiftAWSSharedConfig = AWSSharedConfig
public typealias RedshiftAWSProfileFiles = AWSProfileFiles
public typealias RedshiftAWSProfileFolder = AWSProfileFolder
typealias RedshiftAWSProfileResolver = AWSProfileResolver
typealias RedshiftAWSProfilePlan = AWSProfilePlan
typealias RedshiftAWSKeyCache = AWSKeyCache
