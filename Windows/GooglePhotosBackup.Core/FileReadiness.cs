namespace GooglePhotosBackup.Core;

public static class FileReadiness
{
    /// <summary>False while another program has the file open for writing: Windows refuses to share it for reading
    /// only, so a copy or a download in progress is left for a later run.</summary>
    public static bool NotBeingWritten(string path)
    {
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }
}
