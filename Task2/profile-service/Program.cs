using System.Text.Json;
using Npgsql;

var builder = WebApplication.CreateBuilder(args);

var connectionString = builder.Configuration.GetConnectionString("Profiles")
    ?? Environment.GetEnvironmentVariable("PROFILE_DB_CONNECTION")
    ?? "Host=profile-db;Port=5432;Database=profiles;Username=profile_user;Password=profile_password";

var app = builder.Build();

await EnsureSchema(connectionString);

app.MapGet("/health", () => Results.Ok(new { status = "ok" }));

app.MapPost("/profiles", async (ProfileUpsert request) =>
{
    if (string.IsNullOrWhiteSpace(request.Subject))
    {
        return Results.BadRequest(new { error = "subject is required" });
    }

    var rawProfile = JsonSerializer.Serialize(request.RawProfile ?? new Dictionary<string, object>());

    await using var connection = new NpgsqlConnection(connectionString);
    await connection.OpenAsync();

    await using var command = new NpgsqlCommand("""
        insert into user_profiles (
            subject,
            username,
            email,
            first_name,
            last_name,
            source,
            raw_profile,
            updated_at
        )
        values (
            @subject,
            @username,
            @email,
            @first_name,
            @last_name,
            @source,
            @raw_profile::jsonb,
            now()
        )
        on conflict (subject) do update set
            username = excluded.username,
            email = excluded.email,
            first_name = excluded.first_name,
            last_name = excluded.last_name,
            source = excluded.source,
            raw_profile = excluded.raw_profile,
            updated_at = now();
        """, connection);

    command.Parameters.AddWithValue("subject", request.Subject);
    command.Parameters.AddWithValue("username", (object?)request.Username ?? DBNull.Value);
    command.Parameters.AddWithValue("email", (object?)request.Email ?? DBNull.Value);
    command.Parameters.AddWithValue("first_name", (object?)request.FirstName ?? DBNull.Value);
    command.Parameters.AddWithValue("last_name", (object?)request.LastName ?? DBNull.Value);
    command.Parameters.AddWithValue("source", (object?)request.Source ?? "keycloak");
    command.Parameters.AddWithValue("raw_profile", rawProfile);

    await command.ExecuteNonQueryAsync();

    return Results.Ok(new { status = "saved" });
});

app.MapGet("/profiles/{subject}", async (string subject) =>
{
    await using var connection = new NpgsqlConnection(connectionString);
    await connection.OpenAsync();

    await using var command = new NpgsqlCommand("""
        select subject, username, email, first_name, last_name, source, raw_profile::text, updated_at
        from user_profiles
        where subject = @subject;
        """, connection);
    command.Parameters.AddWithValue("subject", subject);

    await using var reader = await command.ExecuteReaderAsync();
    if (!await reader.ReadAsync())
    {
        return Results.NotFound();
    }

    return Results.Ok(new
    {
        subject = reader.GetString(0),
        username = reader.IsDBNull(1) ? null : reader.GetString(1),
        email = reader.IsDBNull(2) ? null : reader.GetString(2),
        firstName = reader.IsDBNull(3) ? null : reader.GetString(3),
        lastName = reader.IsDBNull(4) ? null : reader.GetString(4),
        source = reader.GetString(5),
        rawProfile = JsonSerializer.Deserialize<JsonElement>(reader.GetString(6)),
        updatedAt = reader.GetDateTime(7)
    });
});

app.Run();

static async Task EnsureSchema(string connectionString)
{
    const int maxAttempts = 30;

    for (var attempt = 1; attempt <= maxAttempts; attempt++)
    {
        try
        {
            await using var connection = new NpgsqlConnection(connectionString);
            await connection.OpenAsync();

            await using var command = new NpgsqlCommand("""
                create table if not exists user_profiles (
                    subject text primary key,
                    username text,
                    email text,
                    first_name text,
                    last_name text,
                    source text not null,
                    raw_profile jsonb not null,
                    updated_at timestamptz not null default now()
                );
                """, connection);

            await command.ExecuteNonQueryAsync();
            return;
        }
        catch (NpgsqlException) when (attempt < maxAttempts)
        {
            await Task.Delay(TimeSpan.FromSeconds(2));
        }
    }
}

public sealed record ProfileUpsert(
    string Subject,
    string? Username,
    string? Email,
    string? FirstName,
    string? LastName,
    string? Source,
    Dictionary<string, object>? RawProfile
);
