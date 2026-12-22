# home.mikemjharris.com: the household's site (decision 0004 in mikemjharris/personal). The same app and image
# as personal.mikemjharris.com, with its own function, table, bucket, Google sign-in client, allowlist and
# session secret, so nothing is shared between the two at run time. Sections: the house and money. Signing
# in is Google plus a passkey.
#
# Set up by hand before the first apply, once (kept out of this public repo):
#   aws ssm put-parameter --profile web --type String --name /home/allowed-emails --value 'a@example.com,b@example.com'
#   aws ssm put-parameter --profile web --type String --name /home/google-client-id --value '....apps.googleusercontent.com'
#   aws ssm put-parameter --profile web --type SecureString --name /home/session-secret --value "$(openssl rand -base64 48)"
# The client ID is a Google OAuth "Web application" client in an External, Testing-mode consent screen whose
# test users are the same emails; its authorised JavaScript origin is https://home.mikemjharris.com.
#
# The data (table items, statement files) can be read and written only by the function and by the account's SSO
# administrators: the resource policies below deny everyone else, including the CI roles.

data "aws_ssm_parameter" "home_allowed_emails" {
  name = "/home/allowed-emails"
}

data "aws_ssm_parameter" "home_google_client_id" {
  name = "/home/google-client-id"
}

locals {
  # Who may touch the data itself: the site's function, and SSO administrators (for one-off
  # maintenance such as the initial data copy).
  home_data_principals = [
    "arn:aws:iam::${var.web_account_id}:role/home-function",
    "arn:aws:iam::${var.web_account_id}:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_AdministratorAccess_*",
  ]
}

resource "aws_dynamodb_table" "home" {
  name         = "home"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"
  range_key    = "sk"

  # Generic keys; the app decides what goes under each pk.
  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  lifecycle {
    prevent_destroy = true
  }
}

# Uploaded statements (statements/<account>/<month>/...). Private; only the function reads and writes them.
resource "aws_s3_bucket" "home_media" {
  bucket = "mikemjharris-home-media-${var.web_account_id}"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "home_media" {
  bucket                  = aws_s3_bucket.home_media.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "home_media" {
  bucket = aws_s3_bucket.home_media.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "home_media" {
  bucket = aws_s3_bucket.home_media.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Overwrites and deletes keep the previous version, for 30 days.
resource "aws_s3_bucket_versioning" "home_media" {
  bucket = aws_s3_bucket.home_media.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "home_media" {
  statement {
    sid       = "OnlyTheSiteAndAdmins"
    effect    = "Deny"
    actions   = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion", "s3:RestoreObject"]
    resources = ["${aws_s3_bucket.home_media.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "ArnNotLike"
      variable = "aws:PrincipalArn"
      values   = local.home_data_principals
    }
  }

  statement {
    sid       = "HttpsOnly"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.home_media.arn, "${aws_s3_bucket.home_media.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "home_media" {
  bucket     = aws_s3_bucket.home_media.id
  policy     = data.aws_iam_policy_document.home_media.json
  depends_on = [aws_s3_bucket_public_access_block.home_media]
}

resource "aws_s3_bucket_lifecycle_configuration" "home_media" {
  bucket = aws_s3_bucket.home_media.id
  rule {
    id     = "expire-old-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
  depends_on = [aws_s3_bucket_versioning.home_media]
}

data "aws_iam_policy_document" "home_table_access" {
  statement {
    sid    = "OnlyTheSiteAndAdmins"
    effect = "Deny"
    actions = [
      "dynamodb:GetItem", "dynamodb:BatchGetItem", "dynamodb:Query", "dynamodb:Scan",
      "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:BatchWriteItem",
      "dynamodb:PartiQLSelect", "dynamodb:PartiQLInsert", "dynamodb:PartiQLUpdate", "dynamodb:PartiQLDelete",
      "dynamodb:ExportTableToPointInTime",
    ]
    resources = [aws_dynamodb_table.home.arn]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "ArnNotLike"
      variable = "aws:PrincipalArn"
      values   = local.home_data_principals
    }
  }
}

resource "aws_dynamodb_resource_policy" "home" {
  resource_arn = aws_dynamodb_table.home.arn
  policy       = data.aws_iam_policy_document.home_table_access.json
}

module "home" {
  source = "../../modules/lambda-site"
  providers = {
    aws           = aws
    aws.us_east_1 = aws.us_east_1
  }

  name         = "home"
  domain_names = ["home.${var.domain}"]
  zone_id      = data.aws_route53_zone.main.zone_id

  # The first image, pushed by the app's CI; later deploys come from the app's repo while Terraform ignores them.
  image_uri = "702167621683.dkr.ecr.eu-west-2.amazonaws.com/home:fd7bdcae3eb405cc105e08bc33f089e02c493505"

  memory_mb       = 512
  timeout_seconds = 30

  environment = {
    TABLE                = aws_dynamodb_table.home.name
    PUBLIC_ORIGIN        = "https://home.${var.domain}"
    ALLOWED_EMAILS       = data.aws_ssm_parameter.home_allowed_emails.value
    GOOGLE_CLIENT_ID     = data.aws_ssm_parameter.home_google_client_id.value
    SESSION_SECRET_PARAM = "/home/session-secret"
    MEDIA_BUCKET         = aws_s3_bucket.home_media.bucket
    # The household's sections, and Google plus a passkey to sign in (decision 0004 in the app's repo).
    SECTIONS        = "house,money"
    SITE_TITLE      = "Home"
    REQUIRE_PASSKEY = "1"
  }

  # A new site, so CloudFront sends the header from the start.
  enforce_origin_verify = true

  # Never cached: the API and every section's pages, which need a session.
  # Only the sign-in page and its script and styles use the default cache.
  # A new section adds its folder here.
  uncached_paths = ["/api/*", "/house/*", "/money/*"]

  # A new name: nothing to overwrite.
  serve_dns = true

  # The same app repo as the personal site deploys here too.
  github_repo              = var.personal_github_repo
  github_subject           = var.personal_github_subject
  github_oidc_provider_arn = data.aws_iam_openid_connect_provider.github.arn

  version_json_headers_policy_id = aws_cloudfront_response_headers_policy.version_json.id
}

data "aws_iam_policy_document" "home_table" {
  statement {
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:DeleteItem", "dynamodb:Query"]
    resources = [aws_dynamodb_table.home.arn]
  }

  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["${aws_s3_bucket.home_media.arn}/statements/*"]
  }

  statement {
    actions   = ["ssm:GetParameter"]
    resources = ["arn:aws:ssm:*:${var.web_account_id}:parameter/home/session-secret"]
  }

  # The SecureString's default aws/ssm key, only when SSM decrypts on the function's behalf.
  statement {
    actions   = ["kms:Decrypt"]
    resources = ["*"]
    condition {
      test     = "StringLike"
      variable = "kms:ViaService"
      values   = ["ssm.*.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "home_table" {
  name   = "home-data"
  role   = module.home.function_role_name
  policy = data.aws_iam_policy_document.home_table.json
}
