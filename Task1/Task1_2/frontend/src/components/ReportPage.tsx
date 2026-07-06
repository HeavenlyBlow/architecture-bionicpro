import React, { useEffect, useState } from 'react';

type CurrentUser = {
  subject: string;
  username: string;
  email?: string;
  roles: string[];
};

const apiUrl = process.env.REACT_APP_API_URL || '';

const ReportPage: React.FC = () => {
  const [user, setUser] = useState<CurrentUser | null>(null);
  const [initialized, setInitialized] = useState(false);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    const loadUser = async () => {
      try {
        const response = await fetch(`${apiUrl}/auth/me`, {
          credentials: 'include'
        });

        if (response.ok) {
          setUser(await response.json());
        }
      } catch (err) {
        setError(err instanceof Error ? err.message : 'Unable to check session');
      } finally {
        setInitialized(true);
      }
    };

    loadUser();
  }, []);

  const login = () => {
    window.location.href = `${apiUrl}/auth/login`;
  };

  const logout = async () => {
    await fetch(`${apiUrl}/auth/logout`, {
      method: 'POST',
      credentials: 'include'
    });
    setUser(null);
  };

  const downloadReport = async () => {
    try {
      setLoading(true);
      setError(null);

      const response = await fetch(`${apiUrl}/reports`, {
        credentials: 'include'
      });

      if (!response.ok) {
        throw new Error('Report request failed');
      }

      const report = await response.json();
      const blob = new Blob([JSON.stringify(report, null, 2)], {
        type: 'application/json'
      });
      const url = window.URL.createObjectURL(blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = `bionicpro-report-${report.owner?.username || 'user'}.json`;
      document.body.appendChild(link);
      link.click();
      link.remove();
      window.URL.revokeObjectURL(url);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'An error occurred');
    } finally {
      setLoading(false);
    }
  };

  if (!initialized) {
    return <div>Loading...</div>;
  }

  if (!user) {
    return (
      <div className="flex flex-col items-center justify-center min-h-screen bg-gray-100">
        <button
          onClick={login}
          className="px-4 py-2 bg-blue-500 text-white rounded hover:bg-blue-600"
        >
          Login
        </button>
      </div>
    );
  }

  return (
    <div className="flex flex-col items-center justify-center min-h-screen bg-gray-100">
      <div className="p-8 bg-white rounded-lg shadow-md">
        <h1 className="text-2xl font-bold mb-6">Usage Reports</h1>
        <div className="mb-6 text-sm text-gray-700">
          Signed in as {user.username}
        </div>
        
        <div className="flex gap-3">
          <button
            onClick={downloadReport}
            disabled={loading}
            className={`px-4 py-2 bg-blue-500 text-white rounded hover:bg-blue-600 ${
              loading ? 'opacity-50 cursor-not-allowed' : ''
            }`}
          >
            {loading ? 'Generating Report...' : 'Download Report'}
          </button>

          <button
            onClick={logout}
            className="px-4 py-2 bg-gray-200 text-gray-900 rounded hover:bg-gray-300"
          >
            Logout
          </button>
        </div>

        {error && (
          <div className="mt-4 p-4 bg-red-100 text-red-700 rounded">
            {error}
          </div>
        )}
      </div>
    </div>
  );
};

export default ReportPage;
