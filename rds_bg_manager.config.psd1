@{
    WindowTitle = "AWS RDS BLUE/GREEN DEPLOYMENT TOOL by WK"
    # Version check only - the tool never downloads or replaces itself.
    # Must be the RAW url of the release repo's src/00-Header.ps1 (that file carries '# VERSION:').
    UpdateUrl = "https://raw.githubusercontent.com/wojtulab/blue-green-aws/refs/heads/main/src/00-Header.ps1"
    # Opened in the browser when a newer version is published, so the files are downloaded by hand.
    RepoUrl = "https://github.com/wojtulab/blue-green-aws"
    LogFileFormat = "rds_manager_{0:yyyyMMdd}.log"
    # Hosts where the SSO automation may type credentials, BEYOND the ones built in (the host of the
    # profile's sso_start_url, signin.aws.amazon.com, login.microsoftonline.com, login.microsoft.com,
    # login.live.com). Needed for a company IdP (ADFS). Exact hosts only: 'login.company.example' allows that
    # page alone. '*.company.example' also allows its subdomains - write it only when you need that.
    # Entries without two labels (e.g. 'company') are ignored with a warning.
    SsoAllowedHosts = @()
    # W-4: hours after a switchover during which deleting the old Blue needs its name typed (Blue/Green has no switch-back).
    ProtectionWindowHours = 24
}
