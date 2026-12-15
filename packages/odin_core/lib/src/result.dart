sealed class Result<S, F> {
  const Result();

  B resolve<B>(
    B Function(S success) onSuccess,
    B Function(F failure) onFailure,
  );

  bool isSuccess() => resolve((_) => true, (_) => false);
}

class Success<S, F> extends Result<S, F> {
  const Success(this.value);

  final S value;

  @override
  B resolve<B>(
    B Function(S success) onSuccess,
    B Function(F failure) onFailure,
  ) {
    return onSuccess(value);
  }
}

class Failure<S, F> extends Result<S, F> {
  const Failure(this.value);

  final F value;

  @override
  B resolve<B>(
    B Function(S success) onSuccess,
    B Function(F failure) onFailure,
  ) {
    return onFailure(value);
  }
}
