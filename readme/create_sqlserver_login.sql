-- create_sqlserver_login.sql - minimal SQL login for Check-SqlVersions.ps1 (SQL Server 2008 and newer, one batch, no GO).
-- Run once per instance as sysadmin (SSMS or: sqlcmd -S host -E -i create_sqlserver_login.sql).
-- The login gets ONLY the server-level CONNECT SQL that every login has (public). The scan needs nothing else:
-- SERVERPROPERTY() and @@VERSION are readable by public. No database user, no server role, no database list.
-- SET THE PASSWORD BELOW before running (the script refuses to run while @pwd is NULL or shorter than 14 characters).

DECLARE @login sysname        = N'svc_versioncheck';
DECLARE @pwd   nvarchar(128)  = NULL;   -- <- put the password here, e.g. N'...'  (replace NULL)
DECLARE @sql   nvarchar(max);

IF @pwd IS NULL OR LEN(@pwd) < 14
BEGIN
    DECLARE @len int = ISNULL(LEN(@pwd), 0);
    RAISERROR('Set a password of at least 14 characters in @pwd first (it has %d now).', 16, 1, @len);
    RETURN;
END
IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = @login)
BEGIN
    RAISERROR('Login already exists - nothing changed (drop it first or change @login).', 16, 1);
    RETURN;
END

SET @sql = N'CREATE LOGIN ' + QUOTENAME(@login) + N' WITH PASSWORD = N''' + REPLACE(@pwd, N'''', N'''''')
         + N''', DEFAULT_DATABASE = [master], CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;';   -- never expires: a scan must not break on a Monday
EXEC (@sql);

-- the login cannot even list the databases of the instance
SET @sql = N'DENY VIEW ANY DATABASE TO ' + QUOTENAME(@login) + N';';
EXEC (@sql);

PRINT 'Login ' + @login + ' created. Test: sqlcmd -S <host> -U ' + @login + ' -P <password> -Q "<the SELECT below>"';

/* The ONLY query Check-SqlVersions.ps1 runs (run it as the new login to check it works):

SELECT CONVERT(varchar(32),  SERVERPROPERTY('ProductVersion'))     AS ProductVersion,
       CONVERT(varchar(32),  SERVERPROPERTY('ProductLevel'))       AS ProductLevel,
       CONVERT(varchar(32),  SERVERPROPERTY('ProductUpdateLevel')) AS ProductUpdateLevel,   -- NULL before SQL Server 2017
       CONVERT(varchar(128), SERVERPROPERTY('Edition'))            AS Edition,
       @@VERSION                                                   AS FullVersion;

Remove the login when the audit is over:
   DROP LOGIN [svc_versioncheck];
*/
